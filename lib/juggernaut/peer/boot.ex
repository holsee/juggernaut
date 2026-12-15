defmodule Juggernaut.Peer.Boot do
  @moduledoc """
  Boots a worker: run once inside a fresh `:peer`, before any job (design notes §10.5).

  `boot/1` goes through these stages, timing each:

    1. `:project` - cd into the sandbox, start Mix in `:test`, load the sandbox's
       `mix.exs` with type inference off (as the sandbox compile does, so Mix sees the
       same options and does not recompile), and run `app.config --no-compile
       --no-deps-check` (load paths, the project's config). The compile phase has built the
       sandbox and its dependencies before any worker boots, so the check it skips would
       find nothing to do; it was most of a boot (2 s of a 4.4 s boot on a small fixture),
       paid again by every recycle and boot-lane job. The worker's environment
       (`MIX_TEST_PARTITION`) was set by `:peer` before this, so the config sees it;
    2. `:setup` - on any worker but a boot-lane one, start counting the functions run
       (`Juggernaut.Peer.Footprint.arm_boot/1`, until the `:tests` stage ends); then the
       `worker_setup` tasks (by default the steps of the project's `test`
       alias other than `test`, such as `ecto.create` and `ecto.migrate`), each retried
       `retries` times, `backoff_ms` apart and doubling, before the boot fails;
    3. `:start` - on a boot-lane worker, mark the `progress` file (`mark_switched/1`)
       and set its switch; on any other, start recording
       the boot set (`Juggernaut.Peer.Recorder.arm_boot/0`, the switch in probe mode);
       then `app.start`;
    4. `:tests` - `ExUnit.start(autorun: false)`, each test path's `test_helper.exs`, and
       the test files (Mix's `test_load_filters`, default `*_test.exs`) required once, with
       the compile tracer on (`Juggernaut.Peer.CompileTrace`: what they compile in from the
       project, for the result cache), and the
       `ExUnit.after_suite/1` callbacks they registered dropped (`drop_after_suite/0`).
       With `test_files`, only those are required, and the others wait for a job that
       asks for them (`load_pending/0`);
       then the boot set is taken and the switch set back to 0 (not on a boot-lane
       worker, whose mutant stays on);
    5. `:ready` - one run with no test selected, which empties ExUnit's module queue (test
       modules register themselves when they load); the test inventory; the partition
       facts; the state snapshot (`Juggernaut.Peer.Snapshot`) and the health fingerprint
       (`Juggernaut.Peer.Health`) that every job is compared against.

  Before any stage the worker leaves SIGTERM to the OS (`:os.set_signal/2`), so a worker
  terminated from outside dies by the signal, which the controller reads from its exit
  status (`Juggernaut.Pool.Signal`), rather than stopping cleanly as a halting mutant does.

  A boot can stop after the first stage: `park/1` runs `:project` only and leaves the peer
  parked (a fresh VM with the project loaded, no database touched, the app not started,
  no test file loaded), and `resume/1` runs the other four later, with options merged
  over the parked ones (a boot-lane job's switch and progress file). A parked peer is a
  worker's spare (`Juggernaut.Pool.Worker`): nothing it has done depends on the switch or
  on the database, so a recycle or a boot-lane job that takes it skips the VM start and
  the project load and loses nothing. `boot/1` is `park/1` then `resume/1`.

  The stages run in a keeper process that lives as long as the worker (`kept/1`), so what
  the test helpers own outlives the boot, as under `mix test`. It returns `{:ok, info}` or
  `{:error, %{stage: stage, message: message}}`; nothing it does raises past it. The info carries the inventory (each test's file, line and
  whether the project's tag filters exclude it), the databases of the project's Ecto
  repos (the partition check), the boot set (`boot_sites`: the sites hit from app start to
  the test files loaded), what the test files compile in from the project (`compile`,
  `Juggernaut.Peer.CompileTrace.collected/2`), the stage clocks in milliseconds, and memory.

  This module runs inside workers and is never mutated.
  """

  alias Juggernaut.Peer.CompileTrace
  alias Juggernaut.Peer.Footprint
  alias Juggernaut.Peer.Formatter
  alias Juggernaut.Peer.Health
  alias Juggernaut.Peer.Recorder
  alias Juggernaut.Peer.Reload
  alias Juggernaut.Peer.Runner
  alias Juggernaut.Peer.Snapshot
  alias Juggernaut.Peer.Switch
  alias Juggernaut.Peer.TestOutput

  @state_key {__MODULE__, :state}
  @parked_key {__MODULE__, :parked}
  @keeper :juggernaut_boot_keeper
  @peer_modules [
    CompileTrace,
    Footprint,
    Formatter,
    Health,
    Recorder,
    Reload,
    Runner,
    Snapshot,
    Switch,
    TestOutput
  ]

  # The tags ExUnit sets on every test (and on doctests), which say nothing of its lane.
  @exunit_tags [:file, :line, :module, :test, :async, :registered, :describe, :describe_line] ++
                 [:test_type, :doctest, :doctest_line, :doctest_data, :test_pid]

  @type opts :: %{
          required(:sandbox) => Path.t(),
          optional(:setup) => :test_alias | [String.t()],
          optional(:lasting) => [atom()],
          optional(:lasting_servers) => [module()],
          optional(:retries) => non_neg_integer(),
          optional(:backoff_ms) => non_neg_integer(),
          optional(:switch) => integer(),
          optional(:progress) => Path.t(),
          optional(:env_names) => [String.t()],
          optional(:test_files) => [Path.t()] | nil
        }

  @type test_info :: %{
          file: String.t(),
          line: pos_integer(),
          excluded?: boolean(),
          tags: [atom()]
        }

  @type info :: %{
          tests: %{{module(), atom()} => test_info()},
          databases: [String.t()],
          boot_sites: [pos_integer()],
          boot_footprint: [Footprint.function_ref()] | :incomplete | nil,
          compile: %{graph: map(), externals: map()},
          env: %{String.t() => String.t() | nil},
          clocks: %{atom() => non_neg_integer()},
          memory: non_neg_integer(),
          schedulers: pos_integer()
        }

  @defaults %{setup: :test_alias, lasting: [], retries: 4, backoff_ms: 500, switch: 0}

  @doc "Boots the worker (see the module doc): `park/1`, then `resume/1` with no overrides."
  @spec boot(opts()) :: {:ok, info()} | {:error, %{stage: atom(), message: String.t()}}
  def boot(opts) do
    with {:ok, _parked} <- park(opts), do: resume(%{})
  end

  @doc """
  Runs the `:project` stage in a new keeper (`kept/1`) and parks the peer there:
  `{:ok, %{clocks: clocks}}`, or the stage's error. Nothing in it reads the switch or
  touches the database, so the peer can wait beside a worker whose peer uses the same
  partition. `resume/1` boots it the rest of the way.
  """
  @spec park(opts()) :: {:ok, %{clocks: map()}} | {:error, %{stage: atom(), message: String.t()}}
  def park(opts) do
    # Loaded before Mix runs: Mix prunes code paths it does not know, and the worker's
    # own modules must stay callable (`Juggernaut.Peer.Switch` from every metamutant).
    Enum.each(@peer_modules, &Code.ensure_loaded!/1)
    # A SIGTERM kills the worker by the signal, as SIGKILL does. The VM's own handler
    # would stop it cleanly, with exit status 0 like `System.halt(0)`, so the controller
    # could not tell a worker terminated from outside from a mutant that halts
    # (`Juggernaut.Pool.Signal`, design notes §10.7).
    :ok = :os.set_signal(:sigterm, :default)
    opts = Map.merge(@defaults, opts)

    kept(fn ->
      with {:ok, acc} <- run_stages([project: &project/1], %{opts: opts, clocks: %{}}) do
        Process.put(@parked_key, acc)
        Process.register(self(), @keeper)
        {:ok, %{clocks: acc.clocks}}
      end
    end)
  end

  @doc """
  Boots a parked peer the rest of the way (`:setup`, `:start`, `:tests`, `:ready`) in its
  keeper, with `overrides` merged over the options `park/1` was given (a boot-lane job's
  `switch` and `progress`). The info's clocks hold every stage's, `:project` included.
  A peer that was never parked, or a keeper that is gone, is an error of the `:boot`
  stage.
  """
  @spec resume(map()) :: {:ok, info()} | {:error, %{stage: atom(), message: String.t()}}
  def resume(overrides) do
    in_keeper(fn ->
      acc = Process.get(@parked_key)
      acc = %{acc | opts: Map.merge(acc.opts, overrides)}

      stages(
        [setup: &setup/1, start: &start/1, tests: &tests/1, ready: &ready/1],
        acc
      )
    end)
  end

  defp in_keeper(fun) do
    case Process.whereis(@keeper) do
      nil ->
        {:error, %{stage: :boot, message: "the peer was not parked: no keeper"}}

      keeper ->
        ref = Process.monitor(keeper)
        send(keeper, {:juggernaut_continue, fun, self(), ref})

        receive do
          {^ref, result} ->
            Process.demonitor(ref, [:flush])
            result

          {:DOWN, ^ref, :process, ^keeper, reason} ->
            {:error, %{stage: :boot, message: "the boot process exited: #{inspect(reason)}"}}
        end
    end
  end

  @doc """
  Runs `fun` in a process that outlives the call (the keeper) and returns its result.
  `:peer.call/4` runs `boot/1` in a process that exits once it returns, and under `mix
  test` the test helper runs in the process that lives for the whole run: what a helper
  owns (a named ETS table, a process linked to it) must outlive the boot, or the first
  job finds it gone. A keeper that exits before answering is an error of the `:boot`
  stage.
  """
  @spec kept((-> result)) :: result | {:error, %{stage: :boot, message: String.t()}}
        when result: term()
  def kept(fun) do
    caller = self()
    ref = make_ref()

    {pid, monitor} =
      spawn_monitor(fn ->
        send(caller, {ref, fun.()})
        keep()
      end)

    receive do
      {^ref, result} ->
        Process.demonitor(monitor, [:flush])
        result

      {:DOWN, ^monitor, :process, ^pid, reason} ->
        {:error, %{stage: :boot, message: "the boot process exited: #{inspect(reason)}"}}
    end
  end

  # The keeper runs what `resume/1` sends it, so the later stages run in it too.
  defp keep do
    receive do
      {:juggernaut_continue, fun, caller, ref} ->
        send(caller, {ref, fun.()})
        keep()

      _message ->
        keep()
    end
  end

  @stage_names [:project, :setup, :start, :tests, :ready]

  @doc "The names of the boot stages, in order, as a boot's clocks are keyed."
  @spec stage_names() :: [atom()]
  def stage_names, do: @stage_names

  @doc """
  Runs `stages` in order over `acc`, each a function returning `{:ok, acc}` or
  `{:error, message}`, recording each stage's clock in `acc.clocks`. The first error
  stops the boot; a stage that raises, throws or exits is an error of that stage.
  """
  @spec stages([{atom(), (map() -> {:ok, map()} | {:error, String.t()})}], map()) ::
          {:ok, info()} | {:error, %{stage: atom(), message: String.t()}}
  def stages(stages, acc) do
    with {:ok, acc} <- run_stages(stages, acc),
         do: {:ok, Map.put(acc.info, :clocks, acc.clocks)}
  end

  defp run_stages([], acc), do: {:ok, acc}

  defp run_stages([{stage, fun} | rest], acc) do
    started = System.monotonic_time(:millisecond)

    case guarded(fun, acc) do
      {:ok, acc} ->
        clock = System.monotonic_time(:millisecond) - started
        run_stages(rest, %{acc | clocks: Map.put(acc.clocks, stage, clock)})

      {:error, message} ->
        {:error, %{stage: stage, message: message}}
    end
  end

  defp guarded(fun, acc) do
    fun.(acc)
  rescue
    error -> {:error, Exception.format(:error, error, __STACKTRACE__)}
  catch
    kind, reason -> {:error, Exception.format(kind, reason, __STACKTRACE__)}
  end

  defp project(acc) do
    File.cd!(acc.opts.sandbox)
    Mix.start()
    Mix.env(:test)
    Mix.Local.append_archives()
    Mix.Local.append_paths()
    Code.compile_file("mix.exs")
    inference_off()
    # What the mix command line does before any task: the project's config/config.exs.
    Mix.Task.run("loadconfig")
    # The sandbox is built (`Juggernaut.Schemata`) before any worker boots: checking the
    # compile and the dependencies again would find nothing to do, at a cost per boot.
    Mix.Task.run("app.config", ["--no-compile", "--no-deps-check"])
    {:ok, Map.put(acc, :project, Mix.Project.config())}
  end

  # The sandbox compile turns inference off in the project's `elixirc_options`
  # (`Juggernaut.Schemata.Compile`); the same options here keep any later compile (a setup
  # task that runs `compile`) a no-op instead of a rebuild with different options.
  defp inference_off do
    with true <- Map.has_key?(Code.compiler_options(), :infer_signatures),
         %{name: name, file: file, config: config} <- Mix.ProjectStack.pop() do
      options = Keyword.put(config[:elixirc_options] || [], :infer_signatures, false)
      :ok = Mix.ProjectStack.push(name, Keyword.put(config, :elixirc_options, options), file)
    end
  end

  @doc """
  The `:setup` stage: runs the setup steps (`setup_steps/2`), each retried (`retried/4`).
  Any worker but a boot-lane one (switch 0) first arms counting, so the functions run from
  here to the end of the `:tests` stage are in what started, which every cached result
  rests on (`Juggernaut.Peer.Footprint.take_boot/0`): a setup step (the test alias's `run
  priv/seeds.exs`, one that starts the app) runs the project's code too.
  """
  @spec setup(map()) :: {:ok, map()} | {:error, String.t()}
  def setup(acc) do
    if acc.opts.switch == 0,
      do: Footprint.arm_boot(List.wrap(Keyword.get(acc.project, :app)))

    acc.opts.setup
    |> setup_steps(Keyword.get(acc.project, :aliases, []))
    |> Enum.reduce_while({:ok, acc}, fn step, ok ->
      case retried(step, acc.opts.retries, acc.opts.backoff_ms) do
        :ok -> {:cont, ok}
        {:error, message} -> {:halt, {:error, message}}
      end
    end)
  end

  @doc """
  The setup steps: the given list, or for `:test_alias` the string steps of the
  project's `test` alias that do not run `test` itself.
  """
  @spec setup_steps(:test_alias | [String.t()], keyword()) :: [String.t()]
  def setup_steps(:test_alias, aliases) do
    aliases
    |> Keyword.get(:test, [])
    |> List.wrap()
    |> Enum.filter(&(is_binary(&1) and not test_step?(&1)))
  end

  def setup_steps(steps, _aliases) when is_list(steps), do: steps

  defp test_step?(step), do: step |> OptionParser.split() |> List.first() == "test"

  @doc """
  Runs the Mix task `step` (`"name arg..."`) until it succeeds, at most `retries + 1`
  times, waiting `backoff_ms` before the first retry and twice as long before each next.
  The error names the number of attempts made and the last attempt's message.
  """
  @spec retried(String.t(), non_neg_integer(), non_neg_integer(), (String.t(), [String.t()] ->
                                                                     term())) ::
          :ok | {:error, String.t()}
  def retried(step, retries, backoff_ms, run \\ &Mix.Task.rerun/2) do
    [task | args] = OptionParser.split(step)
    retry(step, fn -> attempt(run, task, args) end, {1, retries + 1}, backoff_ms)
  end

  defp retry(step, attempt, {made, total}, backoff_ms) do
    case attempt.() do
      :ok ->
        :ok

      {:error, message} when made == total ->
        {:error, "#{step} failed after #{attempts(total)}: #{message}"}

      {:error, _message} ->
        Process.sleep(backoff_ms)
        retry(step, attempt, {made + 1, total}, backoff_ms * 2)
    end
  end

  defp attempts(1), do: "1 attempt"
  defp attempts(n), do: "#{n} attempts"

  defp attempt(run, task, args) do
    run.(task, args)
    :ok
  rescue
    error -> {:error, Exception.message(error)}
  catch
    kind, reason -> {:error, Exception.format_banner(kind, reason)}
  end

  # A boot-lane worker starts with its mutant on. Any other worker records the sites hit
  # from here to the end of the `tests` stage (the app starting, the test helpers and the
  # test files loading): the boot set, which no job can test, since none of it runs again.
  defp start(acc) do
    if acc.opts.switch == 0 do
      Recorder.arm_boot()
      Switch.set(Switch.probe())
    else
      mark_switched(acc.opts[:progress])
      Switch.set(acc.opts.switch)
    end

    Mix.Task.run("app.start")
    {:ok, acc}
  end

  @doc """
  Marks, in the file `progress` (when given), that the boot-lane switch is about to go
  on, so that the controller can tell a peer lost from then on (dead or hung) from one
  lost before. A file that cannot be written is left unmarked: the loss then counts as
  an infrastructure error, the conservative answer.
  """
  @spec mark_switched(Path.t() | nil) :: :ok
  def mark_switched(nil), do: :ok

  def mark_switched(progress) do
    _ignored = File.write(progress, "switched")
    :ok
  end

  @doc """
  The `:tests` stage: loads the test helper and the test files (`test_files/2`, those
  `split_files/2` leaves for boot) with the compile tracer on, and puts in `acc` the
  test modules, what the files compiled in (`:compile`, `Juggernaut.Peer.CompileTrace`,
  the doctested modules included), the pending files and, for a worker that counted its
  start, the boot sites and the boot footprint.
  """
  @spec tests(map()) :: {:ok, map()} | {:error, String.t()}
  def tests(acc) do
    ExUnit.start(autorun: false)
    paths = Keyword.get(acc.project, :test_paths, ["test"])
    # What the test files compile in from the project (HOL-183), traced while they load.
    tracers = CompileTrace.start()

    loaded =
      try do
        for path <- paths,
            helper = Path.join(path, "test_helper.exs"),
            File.regular?(helper),
            do: Code.require_file(helper)

        all = test_files(paths, Keyword.get(acc.project, :test_load_filters))
        {files, pending} = split_files(all, Map.get(acc.opts, :test_files))
        with {:ok, modules} <- require_files(files), do: {:ok, modules, pending}
      after
        CompileTrace.stop(tracers)
      end

    with {:ok, modules, pending} <- loaded do
      # A module whose `@on_load` function may read what the app or the test helper set
      # loads now, as under `mix test` on first use (`Footprint.arm_boot/1`).
      if acc.opts.switch == 0, do: Footprint.load_later()
      # Taken first: what follows calls `module_info/1` of every module, which did not run
      # as the app started.
      started = boot_footprint(acc.opts.switch)
      :ok = CompileTrace.doctests(modules)
      root = File.cwd!()
      app = Keyword.fetch!(acc.project, :app)
      sources = CompileTrace.sources(List.wrap(Application.spec(app, :modules)), root)
      compile = CompileTrace.collected(root, sources)
      # What a warm worker must not hot load (`Reload.run/2`): a module the test helper
      # loaded from memory (`Mimic.copy/1`), and one a test file compiled in, as they stand.
      :ok = Reload.remember(root, compile.graph, compile.externals)

      {:ok,
       acc
       |> Map.put(:modules, modules)
       |> Map.put(:compile, compile)
       |> Map.put(:pending_files, pending)
       |> Map.put(:boot_sites, boot_sites(acc.opts.switch))
       |> Map.put(:boot_footprint, started)}
    end
  end

  @doc """
  The test files `all` split into those to load at boot and those left for later
  (`load_pending/0`): all of them at boot when `only` is `nil`, else those of `all` that
  are in `only` at boot and the others later.
  """
  @spec split_files([Path.t()], [Path.t()] | nil) :: {[Path.t()], [Path.t()]}
  def split_files(all, nil), do: {all, []}

  def split_files(all, only) do
    only = MapSet.new(only)
    Enum.split_with(all, &MapSet.member?(only, &1))
  end

  # Requires `files` at once, drops the `ExUnit.after_suite/1` callbacks they registered,
  # and gives the test modules they defined.
  defp require_files(files) do
    case Kernel.ParallelCompiler.require(files, return_diagnostics: true) do
      {:ok, modules, _warnings} ->
        :ok = drop_after_suite()
        {:ok, Enum.filter(modules, &test_module?/1)}

      {:error, errors, _warnings} ->
        {:error, "test files failed to load: #{inspect(errors)}"}
    end
  end

  @doc """
  Loads the test files the boot left for later (its `test_files` option), in the calling
  process, as the `tests` and `ready` stages would have: required at once, their
  `after_suite` callbacks dropped, their modules taken from ExUnit's queue, their tests
  added to the inventory, and the snapshot and health fingerprint taken again, so the
  next job is compared against the worker as it now is. `:ok` (also when nothing was
  left), or `{:error, message}` when a file fails to load.

  A boot-lane job loads only its first run's test files at boot and the others before
  its next run (`Juggernaut.Runner.BootLane`), so a mutant its first tests kill never
  waits for the whole suite to compile.
  """
  @spec load_pending() :: :ok | {:error, String.t()}
  def load_pending do
    state = state()

    case Map.get(state, :pending_files, []) do
      [] ->
        :ok

      files ->
        with {:ok, modules} <- require_files(files) do
          drain_queue()
          [app] = state.apps
          tests = Map.merge(state.tests, inventory(modules, File.cwd!()))
          :persistent_term.put(@state_key, Map.merge(state, observed(app, state, tests)))
        end
    end
  end

  # Test modules queue themselves in ExUnit's server as they load; a run that selects
  # nothing takes them, so each job runs only the modules it names.
  defp drain_queue do
    ExUnit.configure(only_test_ids: MapSet.new(), formatters: [], autorun: false)
    ExUnit.run()
  end

  # What every job is compared against: the inventory `tests`, nothing left to load, and
  # the snapshot and fingerprint of the worker as it now is. `lasting` holds the lasting
  # supervisors (`:lasting`) and servers (`:lasting_servers`): the boot options or the state.
  defp observed(app, lasting, tests) do
    owners = [app | List.wrap(Application.spec(app, :modules))]

    %{
      tests: tests,
      pending_files: [],
      snapshot: Snapshot.take(owners, [app], Map.get(lasting, :lasting_servers, [])),
      fingerprint: Health.fingerprint([app], lasting.lasting)
    }
  end

  @doc """
  Removes the `ExUnit.after_suite/1` callbacks the test helpers and test files
  registered. A worker calls `ExUnit.run/1` once per job, and each call would run them,
  though no job is the end of the suite. A callback written for the end of a whole run,
  such as one reading a table its helper's process owned, can fail in a job and fail
  it; and its report would come once per job. Returns `:ok`.
  """
  @spec drop_after_suite() :: :ok
  def drop_after_suite, do: ExUnit.configure(after_suite: [])

  @doc "The worker's own modules, loaded before Mix prunes the code paths (`boot/1`)."
  @spec peer_modules() :: [module()]
  def peer_modules, do: @peer_modules

  defp boot_sites(0) do
    Switch.set(0)
    Recorder.take_boot()
  end

  defp boot_sites(_switch), do: []

  defp boot_footprint(0), do: Footprint.take_boot()
  defp boot_footprint(_switch), do: nil

  @doc """
  The test files under `paths`: `.exs` files kept by `filters` (Mix's
  `test_load_filters`: regexes or one-argument functions; default: ending in
  `_test.exs`), sorted.
  """
  @spec test_files([Path.t()], [Regex.t() | (String.t() -> boolean())] | nil) :: [Path.t()]
  def test_files(paths, filters) do
    filters = filters || [&String.ends_with?(&1, "_test.exs")]

    paths
    |> Enum.flat_map(&Path.wildcard(Path.join(&1, "**/*.exs")))
    |> Enum.filter(fn file -> Enum.any?(filters, &keep?(&1, file)) end)
    |> Enum.sort()
  end

  defp keep?(%Regex{} = regex, file), do: Regex.match?(regex, file)
  defp keep?(fun, file) when is_function(fun, 1), do: fun.(file)

  defp test_module?(module), do: function_exported?(module, :__ex_unit__, 0)

  defp ready(acc) do
    drain_queue()

    app = Keyword.fetch!(acc.project, :app)
    tests = inventory(acc.modules, File.cwd!())

    state =
      app
      |> observed(acc.opts, tests)
      |> Map.merge(%{
        apps: [app],
        lasting: acc.opts.lasting,
        lasting_servers: Map.get(acc.opts, :lasting_servers, []),
        lasting_counts: Health.lasting_counts(acc.opts.lasting),
        pending_files: acc.pending_files
      })

    :persistent_term.put(@state_key, state)

    {:ok,
     Map.put(acc, :info, %{
       tests: tests,
       databases: databases(app),
       boot_sites: acc.boot_sites,
       boot_footprint: acc.boot_footprint,
       compile: acc.compile,
       env: Map.new(Map.get(acc.opts, :env_names, []), &{&1, System.get_env(&1)}),
       memory: :erlang.memory(:total),
       schedulers: System.schedulers_online()
     })}
  end

  @doc "The state recorded at boot: the inventory, the snapshot and the fingerprint."
  @spec state() :: map()
  def state, do: :persistent_term.get(@state_key)

  @doc """
  Each test of `modules` by id: its file (relative to `root`), line, exclusion, and the
  tags it has set (to anything but `false` or `nil`) besides those ExUnit sets on every
  test, sorted: what the test lanes are told by (`Juggernaut.TestLanes`).
  """
  @spec inventory([module()], Path.t()) :: %{{module(), atom()} => test_info()}
  def inventory(modules, root) do
    config = ExUnit.configuration()

    for module <- modules, %ExUnit.Test{} = test <- module.__ex_unit__().tests, into: %{} do
      {{module, test.name},
       %{
         file: Path.relative_to(test.tags.file, root),
         line: test.tags.line,
         excluded?: excluded?(test.tags, config),
         tags: set_tags(test.tags)
       }}
    end
  end

  defp set_tags(tags) do
    tags
    |> Enum.filter(fn {key, value} -> key not in @exunit_tags and value not in [nil, false] end)
    |> Enum.map(&elem(&1, 0))
    |> Enum.sort()
  end

  defp excluded?(tags, config) do
    case ExUnit.Filters.eval(config[:include], config[:exclude], tags, []) do
      :ok -> false
      _excluded_or_skipped -> true
    end
  end

  # The database each of the project's Ecto repos uses: workers must not share one.
  defp databases(app), do: app |> Application.get_env(:ecto_repos, []) |> repo_databases()

  @doc """
  The `:database` each of `repos` is configured with (from the repo's `config/0`, as Ecto
  repos have); a module that is not a repo, or a repo with no database, gives none.
  """
  @spec repo_databases([module()]) :: [String.t()]
  def repo_databases(repos) do
    for repo <- repos,
        Code.ensure_loaded?(repo) and function_exported?(repo, :config, 0),
        database = repo.config()[:database],
        do: to_string(database)
  end
end
