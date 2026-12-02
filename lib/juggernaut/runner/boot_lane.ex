defmodule Juggernaut.Runner.BootLane do
  @moduledoc """
  The boot lane (design notes §10.8): a mutant whose site runs while the app starts or the
  tests load is tested on a fresh worker booted with that mutant already on, since no
  job on a warm worker runs that code again.

  `run/2` starts a `Juggernaut.Pool.Worker` (index `:boot`) whose boot sets the switch
  before `app.start`, after marking a progress file (`Juggernaut.Peer.Boot.mark_switched/1`).
  How a failed boot counts (`boot_failure/2`):

    * it fails in the `start` or `tests` stage (the switch is on: the app does not
      start, or the test helpers or files do not load): a kill of kind `:boot`;
    * the peer is lost once the progress file is marked (the switch is on): it died by a
      signal (`{:died, signal, message}`, exit 137 and the like: the runner boots the
      mutant once more, design notes §10.7), died otherwise (`System.halt/1`, a VM
      abort) - a kill of kind `:crash` - or hung past the boot timeout - a kill of kind
      `:timeout`;
    * anything else fails before the switch is on (the `project` or `setup` stage, or a
      peer lost before the mark): nothing to do with the mutant, an infrastructure error.

  Otherwise the whole suite runs with the mutant on and `max_failures: 1`, in its lanes
  (`Juggernaut.Runner.Schedule.stages/3`): its unit tests, then, when they all pass, its
  `:integration` tests, each lane's part of the `:strike` first when there is one
  (`staged/3`). The job's result, with the test lists of the runs it made, in order,
  under `:runs`, is returned for the runner to classify. With `:replay` (such a list of
  runs) those runs are made instead, in the same order, until one does not pass
  (`replay/3`): with switch 0, a struck kill's control. Each run has its lane's per-test
  timeout and deadline. The worker is stopped and the progress file removed either way.

  With `:files` (each test's file), a job of more than one run boots with only its first
  run's test files loaded (`lazy_files/2`), and loads the others before its next run
  (`Juggernaut.Peer.Boot.load_pending/0`): compiling the whole suite on a worker's two
  schedulers is most of a boot, and a struck kill (and its control, which loads the same
  files) needs only its strike's. A job that runs on past its first run has every test
  file loaded before its second, so a survivor has loaded and run the whole suite with
  the mutant on, as before. A file that fails to load then (the mutant on) is a kill of
  kind `:boot`, as at boot. A boot that fails to load its first run's files is booted
  again with every file, since a test file can need a module another one defines: only
  that boot's failure counts.
  """

  alias Juggernaut.Config
  alias Juggernaut.Error
  alias Juggernaut.FileGuard
  alias Juggernaut.Pool.Env
  alias Juggernaut.Pool.Worker
  alias Juggernaut.Runner.Classify
  alias Juggernaut.Runner.Schedule

  @mutant_stages [:start, :tests]

  @type outcome ::
          {:killed, :boot | :crash | :timeout, String.t()}
          | {:died, String.t(), String.t()}
          | {:ran, map()}
          | {:error, Error.t()}

  @doc """
  Runs the mutant `switch` in the boot lane. Options:

    * `:tests` (required) - the runnable tests of the suite (`[{module, name}]`);
    * `:worker` (required) - `Juggernaut.Pool.Worker` options other than `:index`
      (`:sandbox`, `:env`, `:boot`, ...);
    * `:strike` (`[]`) - tests of `:tests` to run first in their lane, the rest of the
      lane only when they all pass (`staged/3`);
    * `:integration` (`[]`) - the integration tests of `:tests`, run after the others
      have all passed;
    * `:replay` - the `:runs` of an earlier outcome, made again in the same order in place
      of the suite (`replay/3`; `:strike` is then ignored);
    * `:seed` (0), `:timeout_ms` (per test, 60 000), `:deadline_ms` (each run's, default
      the per-test timeout for each test of the suite), and `:integration_timeouts`
      (`{timeout_ms, deadline_ms}` of a run of integration tests only; default the
      same as the others);
    * `:slot` (1) and `:slot_env` - the runner's slot this boot takes, and a function of
      the slot giving the worker's `:env` (`Juggernaut.Pool.Env.render/3` with
      `{:boot, slot}`), so boots running at once in different slots each have their own
      test partition and database;
    * `:held` - `%{slot => pid}` from `start_held/2`: the slot's held worker boots the
      mutant from its parked spare (`Juggernaut.Pool.Worker.reboot/2`) in place of a new
      worker, and its peer is stopped after the job (`retire/1`). A slot with none gets a
      new worker, as with no `:held`.
  """
  @spec run(non_neg_integer(), keyword()) :: outcome()
  def run(switch, opts) do
    opts = Keyword.put(opts, :test_files, lazy_files(first_run(opts), opts))

    case booted_run(switch, opts) do
      :load_all -> booted_run(switch, Keyword.put(opts, :test_files, nil))
      outcome -> outcome
    end
  end

  defp booted_run(switch, opts) do
    progress = progress_path()

    case Map.fetch(Keyword.get(opts, :held, %{}), Keyword.get(opts, :slot, 1)) do
      {:ok, held} -> held_run(held, switch, opts, progress)
      :error -> fresh_run(switch, opts, progress)
    end
  end

  # The tests of the job's first run: its first replayed run, or its first stage.
  defp first_run(opts) do
    case Keyword.fetch(opts, :replay) do
      {:ok, [first | _more]} -> first
      _none -> hd(stages(opts))
    end
  end

  @doc """
  The test files to load at boot for a job whose first run is `first`, given `run/2`
  options: `nil` (every file) with no `:files` or for a job of one run (one stage and no
  `:replay`), else the files of `first`'s tests (`:files`, by test), sorted. A replay's
  first run is the kill's, whose boot loaded the same files.
  """
  @spec lazy_files([{module(), atom()}], keyword()) :: [Path.t()] | nil
  def lazy_files(first, opts) do
    with {:ok, files} <- Keyword.fetch(opts, :files),
         true <- Keyword.has_key?(opts, :replay) or length(stages(opts)) > 1 do
      first |> Enum.map(&Map.fetch!(files, &1)) |> Enum.uniq() |> Enum.sort()
    else
      _all -> nil
    end
  end

  defp held_run(worker, switch, opts, progress) do
    worker
    |> Worker.reboot(%{switch: switch, progress: progress, test_files: opts[:test_files]})
    |> outcome(worker, switch, opts, progress)
  after
    Worker.retire(worker)
    remove(progress)
  end

  defp fresh_run(switch, opts, progress) do
    worker_opts = opts |> Keyword.fetch!(:worker) |> slot_env(opts)

    boot =
      worker_opts
      |> Keyword.get(:boot, %{})
      |> Map.merge(%{switch: switch, progress: progress, test_files: opts[:test_files]})

    {:ok, worker} = Worker.start_link(Keyword.merge(worker_opts, index: :boot, boot: boot))

    try do
      worker |> Worker.ready() |> outcome(worker, switch, opts, progress)
    after
      # Unlinked first: the caller must not take the shutdown exit, the peer must.
      Process.unlink(worker)
      GenServer.stop(worker, :shutdown)
      remove(progress)
    end
  end

  @doc """
  Starts a held worker (`Juggernaut.Pool.Worker` with `hold: true` and `spare: :always`)
  for each of `slots`, linked to the caller, from the lane options `opts` (`:worker` and
  `:slot_env`, as `run/2` takes them): `%{slot => pid}`, for `run/2`'s `:held`. Each parks
  a spare at once, which holds no database connection, so every job of the slot finds a
  VM started and the project loaded. Stop them with `stop_held/1`.
  """
  @spec start_held([pos_integer()], keyword()) :: %{pos_integer() => pid()}
  def start_held(slots, opts) do
    Map.new(slots, fn slot ->
      worker_opts = opts |> Keyword.fetch!(:worker) |> slot_env(Keyword.put(opts, :slot, slot))

      {:ok, pid} =
        Worker.start_link(Keyword.merge(worker_opts, index: :boot, hold: true, spare: :always))

      {slot, pid}
    end)
  end

  @doc "Stops the held workers of `start_held/2`. `:ok`."
  @spec stop_held(%{pos_integer() => pid()}) :: :ok
  def stop_held(held) do
    Enum.each(held, fn {_slot, pid} ->
      # Unlinked first: the caller must not take the shutdown exit.
      Process.unlink(pid)
      GenServer.stop(pid, :shutdown)
    end)
  end

  defp slot_env(worker_opts, opts) do
    case Keyword.fetch(opts, :slot_env) do
      {:ok, env_for} -> Keyword.put(worker_opts, :env, env_for.(Keyword.get(opts, :slot, 1)))
      :error -> worker_opts
    end
  end

  defp remove(progress),
    do: FileGuard.rm(progress, root: System.tmp_dir!(), caller: "the boot lane")

  defp progress_path do
    Path.join(System.tmp_dir!(), "juggernaut-boot-#{System.unique_integer([:positive])}")
  end

  # A boot that loaded only some test files and failed to load them is booted again with
  # all of them (`run/2`): a file can need a module another file defines.
  defp outcome({:error, error}, _worker, _switch, opts, progress) do
    case {error, opts[:test_files]} do
      {%Error{details: %{stage: :tests}}, [_ | _]} -> :load_all
      _other -> boot_failure(error, File.exists?(progress))
    end
  end

  # A run's result carries the boot's stage clocks (`:boot_ms`), so a profile can say
  # where a boot-lane job's time went.
  defp outcome({:ok, info}, worker, switch, opts, progress) do
    case ran_outcome(worker, switch, opts, progress) do
      {:ran, result} -> {:ran, Map.put(result, :boot_ms, Map.get(info, :clocks, %{}))}
      other -> other
    end
  end

  defp ran_outcome(worker, switch, opts, _progress) do
    job = %{
      switch: switch,
      seed: Keyword.get(opts, :seed, 0),
      timeout_ms: Keyword.get(opts, :timeout_ms, 60_000),
      max_failures: 1
    }

    first = MapSet.new(first_run(opts))
    lazy? = is_list(opts[:test_files])

    run = fn job ->
      {timeout_ms, deadline_ms} = limits(opts, job.only_test_ids)
      load? = lazy? and not MapSet.equal?(job.only_test_ids, first)

      worker
      |> Worker.run(Map.merge(job, %{timeout_ms: timeout_ms, load_pending: load?}), deadline_ms)
      |> loaded()
    end

    case Keyword.fetch(opts, :replay) do
      {:ok, runs} -> replay(run, job, runs)
      :error -> staged(run, job, stages(opts))
    end
  end

  @doc """
  The per-test timeout and the deadline (ms) of a boot-lane run of `tests`, given `run/2`
  options: `:integration_timeouts` when every one of `tests` is in `:integration` (and
  it is given), else `:timeout_ms` (60 000) and `:deadline_ms` (the per-test timeout for
  each test of the suite).
  """
  @spec limits(keyword(), Enumerable.t()) :: {pos_integer(), pos_integer()}
  def limits(opts, tests) do
    timeout_ms = Keyword.get(opts, :timeout_ms, 60_000)
    suite = length(Keyword.fetch!(opts, :tests))
    unit = {timeout_ms, Keyword.get(opts, :deadline_ms, timeout_ms * max(suite, 1))}
    lane = Keyword.get(opts, :integration_timeouts)

    if lane && Schedule.integration_run?(tests, Keyword.get(opts, :integration, [])),
      do: lane,
      else: unit
  end

  defp stages(opts) do
    tests = Keyword.fetch!(opts, :tests)

    case Schedule.stages(tests, Keyword.get(opts, :integration, []), Keyword.get(opts, :strike)) do
      [] -> [tests]
      stages -> stages
    end
  end

  @doc """
  Whether a kill's `runs` (an outcome's `:runs`) are covered by the boot lane's control:
  they are the first of the runs the suite makes with no strike (its unit tests, then its
  integration tests), as `run/2` is given `opts` (its `:tests` and `:integration`). A
  struck kill's are not, and need a control of their own (`replay/3`).
  """
  @spec lane_runs?([[{module(), atom()}]], keyword()) :: boolean()
  def lane_runs?(runs, opts) do
    lane = opts |> Keyword.delete(:strike) |> stages()
    runs == Enum.take(lane, length(runs))
  end

  @doc """
  The boot-lane job's runs with the mutant on, through `run` (given `job` with its
  `only_test_ids` set; `Juggernaut.Pool.Worker.run/3` on the boot worker), as an
  `t:outcome/0`: each of `stages` (`Juggernaut.Runner.Schedule.stages/3`: the strike's
  part of the unit lane, the rest of it, then the same of the integration lane) in
  order, until one does not pass.

  A run that kills, or gives no verdict, ends it: its result, with the outcomes and
  counts of the runs before it in front, is the outcome. When every run passes, the last
  one's, with the others' in front, is. So a survivor has run the whole suite with the
  mutant on, as with no strike. A result carries the test lists of the runs made, in
  order, under `:runs` (`[tests]`, `[strike]`, `[strike, rest]`, `[unit, integration]`,
  ...).
  """
  @spec staged(
          (map() -> {:ok, map()} | {:error, Error.t()} | {:load_error, String.t()}),
          map(),
          [[{module(), atom()}]]
        ) :: outcome()
  def staged(run, job, [first | more]) do
    staged(run, job, more, run.(only(job, first)), [first])
  end

  defp staged(run, job, [next | more], {:ok, result}, runs) do
    if Classify.job(result).status == :survived,
      do: staged(run, job, more, after_passed(result, run.(only(job, next))), runs ++ [next]),
      else: ran({:ok, result}, runs)
  end

  defp staged(_run, _job, [], last, runs), do: ran(last, runs)
  defp staged(_run, _job, _more, error, runs), do: ran(error, runs)

  # A later run's result with the earlier passed runs' outcomes and counts in front; a run
  # that gave no result (an error, a deadline passed) stands as it is.
  defp after_passed(first, {:ok, %{status: :ok} = rest}) do
    counts = Map.merge(first.counts, rest.counts, fn _key, a, b -> a + b end)
    {:ok, %{rest | outcomes: first.outcomes ++ rest.outcomes, counts: counts}}
  end

  defp after_passed(_first, other), do: other

  @doc """
  Makes `runs` (test lists, as an outcome's `:runs` gives them) again through `run`, in
  order, with `job`'s switch and seed, stopping at the first that does not pass: that
  run's result is the outcome, or the last run's when all pass. With switch 0 on a fresh
  boot it is a struck kill's control (design notes §10.8): the kill's tests in the kill's
  runs with its seed, so in the same order, with every mutant off.
  """
  @spec replay((map() -> {:ok, map()} | {:error, Error.t()} | {:load_error, String.t()}), map(), [
          [{module(), atom()}]
        ]) ::
          outcome()
  def replay(run, job, [tests | more]) do
    case run.(only(job, tests)) do
      {:ok, result} when more != [] ->
        if Classify.job(result).status == :survived,
          do: replay(run, job, more),
          else: ran({:ok, result}, [tests])

      last ->
        ran(last, [tests])
    end
  end

  defp only(job, tests), do: Map.put(job, :only_test_ids, MapSet.new(tests))

  defp ran({:ok, result}, runs), do: {:ran, Map.put(result, :runs, runs)}
  defp ran({:error, error}, _runs), do: {:error, error}
  defp ran({:load_error, message}, _runs), do: {:killed, :boot, message}

  # A run whose test files failed to load (`Juggernaut.Peer.Runner`'s `:load_error`)
  # ran no test: with the mutant on, it is killed as a boot that fails to load them is.
  defp loaded({:ok, %{status: :load_error, message: message}}),
    do: {:load_error, "the test files left for after the first run failed to load: " <> message}

  defp loaded(other), do: other

  @doc """
  How many boot-lane workers run at once, and why, as `{n, reason}` (design notes §10.8).

  `lane` gives the boot-lane `jobs`, the run's `pool` size (its `workers` within the
  connection budget, `Juggernaut.Pool.Env.size/2`) and the pool workers still `live`
  while the lane runs (none in a run of its own, whose pool has stopped; the server's,
  which stay up). Every peer holds the same connections (`Env.per_worker/1`), whatever
  its kind, so:

    * with a `connections` budget, the lane gets what the live workers leave of it (the
      server's pool keeps one peer's room for it: `Juggernaut.Engine.pool_options/2`);
      it never goes over the budget, so when the live workers leave no room (a budget
      that fits one peer, which the server's pool holds) it gets 0 and the reason says
      what budget would give it one;
    * with no budget and no live worker, as many as the pool had: the pool's boot has
      already held that many peers' connections at once;
    * with no budget and live workers, one at a time: nothing says the database takes
      more (set `connections: [budget: N]` to allow more).

  Never more than the pool size or the jobs, never fewer than one but for a budget with
  no room left.
  """
  @spec concurrency(Config.t(), %{
          jobs: non_neg_integer(),
          pool: pos_integer(),
          live: non_neg_integer()
        }) :: {non_neg_integer(), String.t()}
  def concurrency(%Config{} = config, %{jobs: jobs, pool: pool, live: live}) do
    per_worker = Env.per_worker(config)
    {room, why} = room(Keyword.get(config.connections, :budget, :none), per_worker, pool, live)
    n = Enum.min([room, pool, max(jobs, 1)])

    {n, "#{n} at once (#{plural(jobs, "mutant")}, a pool of #{pool}): #{why}"}
  end

  defp room(:none, _per_worker, pool, 0),
    do:
      {pool,
       "no connection budget is set, so as many as the pool's workers, whose connections " <>
         "the pool's boot held at once"}

  defp room(:none, _per_worker, _pool, live),
    do:
      {1,
       "#{plural(live, "pool worker")} stay up and no connection budget is set, so one " <>
         "at a time (set connections: [budget: N] to run more)"}

  defp room(budget, per_worker, _pool, live) do
    fits = max(div(budget, per_worker) - live, 0)

    {fits,
     "a budget of #{budget} connections at #{per_worker} per worker" <>
       if(live > 0, do: ", less #{plural(live, "live pool worker")}", else: "") <>
       no_room(per_worker, live, fits)}
  end

  # The lane never goes over the budget: with no room left it does not run, and the
  # reason says what budget would give it one boot worker.
  defp no_room(_per_worker, _live, fits) when fits >= 1, do: ""

  defp no_room(per_worker, live, _fits),
    do:
      " leaves no room for a boot worker, so the boot lane does not run (a budget of " <>
        "#{per_worker * (live + 1)} gives it one: #{live + 1} peers at #{per_worker})"

  defp plural(1, noun), do: "1 #{noun}"
  defp plural(n, noun), do: "#{n} #{noun}s"

  @doc """
  How the boot-lane worker's boot `error` counts (see the module doc), given whether the
  switch was on (`switched?`: the progress file was marked) when the peer was lost.
  """
  @spec boot_failure(Error.t(), boolean()) :: outcome()
  def boot_failure(%Error{details: %{stage: stage}} = error, _switched?)
      when stage in @mutant_stages,
      do: {:killed, :boot, error.message}

  def boot_failure(%Error{details: %{stage: :peer, lost: :down, signal: signal}} = error, true)
      when is_binary(signal),
      do: {:died, signal, error.message}

  def boot_failure(%Error{details: %{stage: :peer, lost: :down}} = error, true),
    do: {:killed, :crash, error.message}

  def boot_failure(%Error{details: %{stage: :peer, lost: :timeout}} = error, true),
    do: {:killed, :timeout, error.message}

  def boot_failure(error, _switched?), do: {:error, error}
end
