defmodule Mix.Tasks.JuggernautBootRecordRunTest do
  @moduledoc """
  HOL-610, round 3: the code that runs as the workers start, end to end on a copy of
  `test/fixtures/stale_cache` committed to a git repository of its own (the review of
  57978ba, `refute-boot` and `refute-tests-docs-cost`). In each case a gate run writes the
  cache, something changes, and the next gate run reads the cache; the truth is a
  `--no-cache` run after the project's own build in the sandbox is removed. A cached run
  must give the truth's counts, and an edit that changes nothing that ran must keep the
  cached results.

  The cases share one copy, run in order in `setup_all`, so the sandbox's dependencies
  compile once; each case starts from a commit of its own files.
  """
  # Mix.shell/1 and the environment are global, so these tests run serially.
  use Juggernaut.IntegrationCase, async: false

  @moduletag :e2e
  @moduletag timeout: 1_800_000
  @moduletag capture_log: true

  alias Juggernaut.CLI
  alias Juggernaut.Engine
  alias Juggernaut.FixtureProject
  alias Juggernaut.Pool
  alias Juggernaut.PoolHelpers
  alias Juggernaut.Sandbox

  @test_a """
  defmodule ATest do
    use ExUnit.Case

    test "big?" do
      assert A.big?(11)
      refute A.big?(5)
    end
  end
  """

  @test_b """
  defmodule BTest do
    use ExUnit.Case

    test "double" do
      assert B.double(2) == 4
      assert B.double(3) == 6
    end
  end
  """

  # A reads a term that code run at the start puts.
  @term_a "defmodule A do\n  def big?(n), do: n > :persistent_term.get({A, :limit})\nend\n"
  @limits "defmodule A.Limits do\n  def initial, do: 5\nend\n"

  @server """
  defmodule A.Server do
    use GenServer

    def start_link(_arg), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

    @impl true
    def init(nil) do
      :persistent_term.put({A, :limit}, A.Limits.initial())
      {:ok, nil}
    end
  end
  """

  @app """
  defmodule A.App do
    use Application

    def start(_type, _args), do: Supervisor.start_link([A.Server], strategy: :one_for_one)
  end
  """

  @started_only ~s([core: ["lib/**"], exclude: ["lib/app.ex", "lib/server.ex"]]\n)

  # `{case, mix.exs options, files, the change}`: the change gives the files to commit.
  defp cases do
    limits10 = fn _files -> %{"lib/limits.ex" => String.replace(@limits, "5", "10")} end

    [
      # The application's supervisor starts a GenServer whose init/1 reads A.Limits.
      {:app_started, [mod: true],
       %{
         "lib/app.ex" => @app,
         "lib/server.ex" => @server,
         "lib/limits.ex" => @limits,
         "lib/a.ex" => @term_a,
         ".juggernaut.exs" => @started_only
       }, limits10},
      # A value compiled into the code that ran at the start.
      {:compile_time, [mod: true],
       %{
         "lib/app.ex" => """
         defmodule A.App do
           use Application

           @limit A.Limits.initial()

           def start(_type, _args) do
             :persistent_term.put({A, :limit}, @limit)
             Supervisor.start_link([], strategy: :one_for_one)
           end
         end
         """,
         "lib/limits.ex" => @limits,
         "lib/a.ex" => @term_a,
         ".juggernaut.exs" => ~s([core: ["lib/**"], exclude: ["lib/app.ex"]]\n)
       }, limits10},
      # An init/1 that a `use` of another file of the project injects.
      {:use_injects_init, [mod: true],
       %{
         "lib/app.ex" => """
         defmodule A.App do
           use Application

           def start(_type, _args), do: Supervisor.start_link([A.Limits], strategy: :one_for_one)
         end
         """,
         "lib/table.ex" => """
         defmodule A.Table do
           defmacro __using__(_opts) do
             quote do
               use GenServer

               def start_link(_arg), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

               @impl true
               def init(nil) do
                 :persistent_term.put({A, :limit}, 5)
                 {:ok, nil}
               end
             end
           end
         end
         """,
         "lib/limits.ex" => "defmodule A.Limits do\n  use A.Table\nend\n",
         "lib/a.ex" => @term_a,
         ".juggernaut.exs" =>
           ~s([core: ["lib/**"], exclude: ["lib/app.ex", "lib/table.ex", "lib/limits.ex"]]\n)
       }, &edited(&1, "lib/table.ex", "{A, :limit}, 5)", "{A, :limit}, 10)")},
      # A function `@on_load` runs, as its module loads.
      {:on_load, [],
       %{
         "lib/table.ex" => """
         defmodule A.Table do
           @on_load :load

           def load do
             :persistent_term.put({A, :limit}, 5)
             :ok
           end
         end
         """,
         "lib/a.ex" => @term_a,
         ".juggernaut.exs" => ~s([core: ["lib/**"], exclude: ["lib/table.ex"]]\n)
       }, &edited(&1, "lib/table.ex", "{A, :limit}, 5)", "{A, :limit}, 10)")},
      # A setup step of the test alias that runs code of the project.
      {:setup_task, [aliases: ~s(["a.seed", "test"])],
       %{
         "lib/mix/tasks/a.seed.ex" => """
         defmodule Mix.Tasks.A.Seed do
           use Mix.Task

           @impl true
           def run(_args), do: :persistent_term.put({A, :limit}, A.Limits.initial())
         end
         """,
         "lib/limits.ex" => @limits,
         "lib/a.ex" => @term_a,
         ".juggernaut.exs" => ~s([core: ["lib/**"], exclude: ["lib/mix/**"]]\n)
       }, limits10},
      # A setup step that starts the application, before the start stage does.
      {:setup_starts_app, [mod: true, aliases: ~s(["run priv/noop.exs", "test"])],
       %{
         "priv/noop.exs" => ":ok\n",
         "lib/app.ex" => @app,
         "lib/server.ex" => @server,
         "lib/limits.ex" => @limits,
         "lib/a.ex" => @term_a,
         ".juggernaut.exs" => @started_only
       }, limits10},
      # A test file added later whose module body changes what every job sees.
      {:test_file_body, [],
       %{
         "lib/a.ex" =>
           "defmodule A do\n  def big?(n), do: n > Application.get_env(:stale_cache, :limit, 5)\nend\n",
         "lib/setup.ex" =>
           "defmodule A.Setup do\n  def wide!, do: Application.put_env(:stale_cache, :limit, 10)\nend\n",
         ".juggernaut.exs" => ~s([core: ["lib/**"], exclude: ["lib/setup.ex"]]\n)
       },
       fn _files ->
         %{
           "test/z_test.exs" => """
           defmodule ZTest do
             use ExUnit.Case

             A.Setup.wide!()

             test "wide" do
               assert A.big?(11)
             end
           end
           """
         }
       end}
    ]
  end

  # Edits that change nothing that ran: `{case, files, the change, dropped}`, where `dropped`
  # counts the scored results that rest on the outline of the edited file: those, and only
  # those, are measured again.
  defp kept do
    two = %{
      "lib/a.ex" => "defmodule A do\n  def big?(n), do: n > 5\nend\n",
      "lib/b.ex" => "defmodule B do\n  def double(n), do: n * 2\nend\n",
      "test/b_test.exs" => @test_b
    }

    [
      {:function_added_elsewhere, two,
       &edited(&1, "lib/b.ex", "  def double", "  def triple(n), do: n * 3\n\n  def double"), 6},
      {:attribute_added_elsewhere, two,
       &edited(&1, "lib/b.ex", "  def double", "  @note 1\n  def double"), 6},
      {:clause_added_to_a_server,
       Map.merge(two, %{
         "lib/app.ex" => @app,
         "lib/server.ex" =>
           String.replace(
             @server,
             "  end\nend\n",
             "  end\n\n  @impl true\n  def handle_call(:get, _from, state), do: {:reply, state, state}\nend\n"
           ),
         "lib/limits.ex" => @limits,
         "lib/a.ex" => "defmodule A do\n  def big?(n), do: n > 5\nend\n",
         ".juggernaut.exs" =>
           ~s([core: ["lib/**"], exclude: ["lib/app.ex", "lib/server.ex", "lib/limits.ex"]]\n)
       }),
       &edited(
         &1,
         "lib/server.ex",
         "  def handle_call(:get",
         "  def handle_call(:put, _from, state), do: {:reply, :ok, state}\n\n  def handle_call(:get"
       ), 0}
    ]
  end

  setup_all do
    root = FixtureProject.copy!("stale_cache", "boot_record", git: true)
    cover = PoolHelpers.cover_root!("boot_record")
    Mix.shell(Mix.Shell.Process)
    mix = File.read!(Path.join(root, "mix.exs"))

    on_exit(fn ->
      Mix.shell(Mix.Shell.IO)
      PoolHelpers.import_cover(cover)
    end)

    ctx = %{
      env: %{},
      root: root,
      deps_path: Mix.Project.deps_path(),
      worker_opts: PoolHelpers.cover_opts(cover),
      progress: fn _line -> :ok end,
      mix: mix
    }

    %{
      cases: Map.new(cases(), &one_case(ctx, &1)),
      kept: Map.new(kept(), &kept_case(ctx, &1)),
      mimic: mimic(ctx),
      new_module: new_module(ctx),
      struct_field: struct_field(ctx),
      warm: warm(ctx)
    }
  end

  defp edited(files, file, from, to), do: %{file => String.replace(files[file], from, to)}

  defp one_case(ctx, {name, opts, files, change}) do
    files = start_files(ctx, files, opts)
    commit!(ctx.root, files, true)
    first = run(ctx)
    commit!(ctx.root, change.(files))
    cached = run(ctx)
    {name, %{first: first, cached: cached, truth: truth(ctx)}}
  end

  defp kept_case(ctx, {name, files, change, dropped}) do
    files =
      start_files(ctx, files, if(Map.has_key?(files, "lib/app.ex"), do: [mod: true], else: []))

    commit!(ctx.root, files, true)
    first = run(ctx)
    commit!(ctx.root, change.(files))
    {name, %{first: first, cached: run(ctx), dropped: dropped}}
  end

  defp start_files(ctx, files, opts) do
    files
    |> Map.put_new("test/a_test.exs", @test_a)
    |> Map.put_new("test/test_helper.exs", "ExUnit.start()\n")
    |> Map.put("mix.exs", mix_exs(ctx.mix, opts))
  end

  # What Mimic.copy/1 does to a module of the project in test_helper.exs: compiles it again
  # under its name, while the tests load.
  defp mimic(ctx) do
    files =
      start_files(
        ctx,
        %{
          "test/test_helper.exs" => """
          ExUnit.start()
          Code.put_compiler_option(:ignore_module_conflict, true)
          Module.create(A.Helper, quote(do: def(x, do: 1)), Macro.Env.location(__ENV__))
          """,
          "lib/helper.ex" => "defmodule A.Helper do\n  def x, do: 1\nend\n",
          "lib/a.ex" => "defmodule A do\n  def big?(n), do: n > 4 + A.Helper.x()\nend\n",
          ".juggernaut.exs" => ~s([core: ["lib/**"], exclude: ["lib/helper.ex"]]\n)
        },
        []
      )

    commit!(ctx.root, files, true)
    first = run(ctx)
    %{first: first, second: run(ctx)}
  end

  # A new module with its test: the older results are reused, and the run after it misses
  # nothing.
  defp new_module(ctx) do
    commit!(
      ctx.root,
      start_files(ctx, %{"lib/a.ex" => "defmodule A do\n  def big?(n), do: n > 5\nend\n"}, []),
      true
    )

    first = run(ctx)

    commit!(ctx.root, %{
      "lib/c.ex" => "defmodule C do\n  def small?(n), do: n < 3\nend\n",
      "test/c_test.exs" =>
        "defmodule CTest do\n  use ExUnit.Case\n\n  test \"small?\" do\n    assert C.small?(1)\n    refute C.small?(3)\n  end\nend\n"
    })

    added = run(ctx)
    %{first: first, added: added, next: run(ctx)}
  end

  # The cost of a struct a test builds: `%A.Cart{}` in a test compiles as the test file
  # loads, so the struct's module is part of the start, and a new field of it drops every
  # cached result (the guide says so).
  defp struct_field(ctx) do
    cart = "defmodule A.Cart do\n  defstruct items: []\nend\n"

    test_cart = """
    defmodule CartTest do
      use ExUnit.Case

      test "empty" do
        assert %A.Cart{}.items == []
      end
    end
    """

    files =
      start_files(
        ctx,
        %{
          "lib/a.ex" => "defmodule A do\n  def big?(n), do: n > 6\nend\n",
          "lib/cart.ex" => cart,
          "test/cart_test.exs" => test_cart
        },
        []
      )

    commit!(ctx.root, files, true)
    first = run(ctx)

    commit!(ctx.root, %{
      "lib/cart.ex" => String.replace(cart, "items: []", "items: [], note: nil")
    })

    %{first: first, cached: run(ctx)}
  end

  # The server's warm path: one pool, kept by a long-lived process, serves each run; the
  # code its workers ran as they started changes between two runs.
  defp warm(ctx) do
    files =
      start_files(
        ctx,
        %{
          "lib/app.ex" => @app,
          "lib/server.ex" => @server,
          "lib/limits.ex" => @limits,
          "lib/a.ex" => @term_a,
          ".juggernaut.exs" => @started_only
        },
        mod: true
      )

    commit!(ctx.root, files, true)
    {:ok, agent} = Agent.start(fn -> nil end)

    provider = fn request ->
      Agent.get_and_update(
        agent,
        fn
          nil ->
            {:ok, opts} = Engine.pool_options(request, 1)
            {:ok, pid} = Pool.start_link(opts)
            {{:ok, pid}, pid}

          pid ->
            {{:ok, pid}, pid}
        end,
        :infinity
      )
    end

    warm = Map.put(ctx, :pool, provider)
    first = run(warm)
    commit!(ctx.root, %{"lib/limits.ex" => String.replace(@limits, "5", "10")})
    edited = run(warm)
    pool = Agent.get(agent, & &1)
    alive? = Process.alive?(pool)
    # The pool is linked to the agent, so it stops with it; the cold run waits for that.
    ref = Process.monitor(pool)
    Agent.stop(agent, :shutdown)
    assert_receive {:DOWN, ^ref, :process, ^pool, _reason}, 60_000
    %{first: first, edited: edited, pool_alive?: alive?, cold: run(ctx), truth: truth(ctx)}
  end

  defp mix_exs(mix, opts) do
    mix =
      if opts[:mod],
        do:
          String.replace(
            mix,
            "def application, do: [extra_applications: [:logger]]",
            "def application, do: [mod: {A.App, []}, extra_applications: [:logger]]"
          ),
        else: mix

    if opts[:aliases],
      do: String.replace(mix, "deps: [", "aliases: [test: #{opts[:aliases]}],\n      deps: ["),
      else: mix
  end

  # `files` written and committed; with `reset?`, a case starts: nothing else of the last
  # case's is kept but the fixture's own files.
  defp commit!(root, files, reset? \\ false) do
    keep = ~w(mix.exs mix.lock .gitignore test/test_helper.exs)

    if reset? do
      for file <- tracked(root),
          file not in keep,
          not Map.has_key?(files, file),
          do: File.rm!(Path.join(root, file))

      unless Map.has_key?(files, ".juggernaut.exs"),
        do: File.write!(Path.join(root, ".juggernaut.exs"), ~s([core: ["lib/**"]]\n))
    end

    for {file, text} <- files do
      path = Path.join(root, file)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, text)
    end

    FixtureProject.git!(root, ["add", "-A"])

    FixtureProject.git!(root, [
      "-c",
      "user.name=t",
      "-c",
      "user.email=t@t",
      "commit",
      "-qm",
      "case",
      "--allow-empty"
    ])
  end

  defp tracked(root),
    do: root |> FixtureProject.git!(["ls-files"]) |> String.split("\n", trim: true)

  # `--no-cache` with the project's own build in the sandbox removed: compiled afresh.
  defp truth(ctx) do
    File.rm_rf!(Path.join(Sandbox.dir(ctx.root), "_build/test/lib/stale_cache"))
    run(Map.delete(ctx, :pool), ["--no-cache"])
  end

  defp run(ctx, argv \\ []) do
    argv = ["--full" | argv] ++ ~w(--workers 2 --format agent --seed 7)
    code = CLI.run(Mix.Tasks.Juggernaut, argv, Map.delete(ctx, :mix))
    [json] = drain(:info)
    _errors = drain(:error)
    %{code: code, summary: Jason.decode!(json)["summary"]}
  end

  defp drain(kind) do
    receive do
      {:mix_shell, ^kind, [message]} -> [message | drain(kind)]
    after
      0 -> []
    end
  end

  defp miss(0), do: %{}
  defp miss(dropped), do: %{"code" => dropped}

  defp counts(run), do: Map.drop(run.summary["counts"], ["reused"])
  defp reused(run), do: run.summary["counts"]["reused"]

  # The change made a difference, and the cached run saw it as a fresh one does.
  defp assert_truth(%{first: first, cached: cached, truth: truth}) do
    refute counts(first) == counts(truth)
    assert counts(cached) == counts(truth)
    assert {cached.code, cached.summary["verdict"]} == {truth.code, truth.summary["verdict"]}
  end

  for name <- [
        :app_started,
        :compile_time,
        :use_injects_init,
        :on_load,
        :setup_task,
        :setup_starts_app,
        :test_file_body
      ] do
    test "an edit to what ran as the workers started is measured: #{name}", %{cases: cases} do
      assert_truth(cases[unquote(name)])
    end
  end

  for name <- [:function_added_elsewhere, :attribute_added_elsewhere, :clause_added_to_a_server] do
    test "an edit to nothing that ran keeps the results it does not touch: #{name}",
         %{kept: kept} do
      %{first: first, cached: cached, dropped: dropped} = kept[unquote(name)]
      # Every earlier scored result is reused but those of the tests that ran code of the
      # edited file (its outline changed): no edit drops the whole cache. A new function
      # brings mutants of its own, which no test covers.
      scored = counts(first)["killed"] + counts(first)["survived"]
      assert cached.summary["reused"]["miss"]["mutants"] == miss(dropped)
      assert reused(cached) == scored - dropped

      assert Map.take(counts(cached), ~w(killed survived)) ==
               Map.take(counts(first), ~w(killed survived))

      assert cached.summary["reused"]["miss"]["globals"] == nil
    end
  end

  test "a module of the project compiled again as the tests load still lets the cache work",
       %{mimic: mimic} do
    assert mimic.first.summary["cache_written"]["written"]
    assert reused(mimic.second) == mimic.second.summary["counts"]["mutants"]
  end

  test "a new module with its test drops no older result, then or on the next run",
       %{new_module: runs} do
    assert reused(runs.added) == runs.first.summary["counts"]["mutants"]
    assert reused(runs.next) == runs.next.summary["counts"]["mutants"]
  end

  test "a new field of a struct a test builds measures every mutant again, and says why",
       %{struct_field: runs} do
    assert runs.first.summary["cache_written"]["written"]
    assert reused(runs.cached) == 0

    assert runs.cached.summary["reused"]["miss"]["globals"] ==
             "the code that ran as the workers started changed: lib/cart.ex"
  end

  test "a warm pool whose start code changed boots again, and records the truth",
       %{warm: warm} do
    assert warm.pool_alive?
    assert counts(warm.edited) == counts(warm.truth)
    assert counts(warm.cold) == counts(warm.truth)

    assert {warm.cold.code, warm.cold.summary["verdict"]} ==
             {warm.truth.code, warm.truth.summary["verdict"]}

    refute counts(warm.first) == counts(warm.truth)
  end
end
