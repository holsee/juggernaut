defmodule Juggernaut.Coverage.FixtureTest do
  @moduledoc """
  The coverage probe on a real pool: `test/fixtures/genserver_app`, whose app starts a
  singleton reached by calls, a delayed cast and a timer, a subscriber reached by a
  `Registry` broadcast, and a singleton that builds a value at boot; its tests reach
  other functions from a test, from `setup_all` only and from `on_exit` only. One pool
  and one probe serve the module; the boot lane starts its own workers.
  """
  use ExUnit.Case, async: false

  alias Juggernaut.Coverage
  alias Juggernaut.Coverage.Index
  alias Juggernaut.Coverage.Probe
  alias Juggernaut.Pool
  alias Juggernaut.PoolHelpers
  alias Juggernaut.Runner.BootLane
  alias Juggernaut.Schemata
  alias Juggernaut.SchemataHelpers

  @moduletag :fixture
  @moduletag timeout: 600_000

  @files ~w(lib/genserver_app/counter.ex lib/genserver_app/greeter.ex
            lib/genserver_app/format.ex lib/genserver_app/listener.ex)
  @counter_file "test/genserver_app/counter_test.exs"
  @format_file "test/genserver_app/format_test.exs"
  @bump {GenserverApp.CounterTest, :"test bump adds to the total and replies with it"}
  @format_tests [
    {GenserverApp.FormatTest, :"test label leaves zero alone"},
    {GenserverApp.FormatTest, :"test label signs a positive number"}
  ]

  setup_all do
    repo = Path.expand("../../..", __DIR__)
    root = Path.join(Mix.Project.build_path(), "fixture_genserver_root")
    File.rm_rf!(root)
    File.mkdir_p!(root)
    SchemataHelpers.copy_fixture("genserver_app", root)
    mix = root |> Path.join("mix.exs") |> File.read!()
    File.write!(Path.join(root, "mix.exs"), String.replace(mix, ~s("../../.."), inspect(repo)))
    File.cp!(Path.join(repo, "mix.lock"), Path.join(root, "mix.lock"))

    cover = PoolHelpers.cover_root!("genserver_app")
    on_exit(fn -> PoolHelpers.import_cover(cover) end)

    sandbox = Path.join(Mix.Project.build_path(), "fixture_sandbox/genserver_app")
    inputs = SchemataHelpers.inputs(root, @files)

    {:ok, build} =
      Schemata.build(root, inputs, sandbox: sandbox, deps_path: Mix.Project.deps_path())

    worker_opts = [sandbox: sandbox] ++ PoolHelpers.cover_opts(cover)
    pool = start_supervised!({Pool, [size: 2] ++ worker_opts})
    {:ok, infos} = Pool.await(pool)
    tests = infos[1].tests |> Map.values() |> Enum.map(& &1.file) |> Enum.uniq()
    current = Index.current(root, ["test"], tests, @files)

    opts = [
      workers: Pool.workers(pool),
      info: infos[1],
      sites: build.sites,
      current: current
    ]

    {:ok, coverage} = Coverage.run(build.mutants, opts)

    %{
      build: build,
      coverage: coverage,
      opts: opts,
      info: infos[1],
      worker_opts: worker_opts
    }
  end

  # The first of the mutants of that operator on that code (they share a site).
  defp mutant(context, module, function, operator, original) do
    [mutant | _same_site] =
      for %{module: ^module, function: ^function, operator: ^operator, original: ^original} =
            mutant <- context.build.mutants,
          do: mutant

    mutant
  end

  defp selection(context, module, function, operator, original),
    do: context.coverage.selections[mutant(context, module, function, operator, original).id]

  test "the first probe probes every test file", context do
    assert context.coverage.stale == {:all, "there is no coverage index"}

    assert context.coverage.probed |> Map.keys() |> Enum.sort() ==
             [
               @counter_file,
               @format_file,
               "test/genserver_app/greeter_test.exs",
               "test/genserver_app/limits_test.exs",
               "test/genserver_app/listener_test.exs"
             ]
  end

  test "a call into the singleton selects the calling test only", context do
    assert selection(
             context,
             GenserverApp.Counter,
             {:handle_call, 3},
             :arithmetic,
             "state.total + n"
           ) ==
             %{selection: :tests, tests: [@bump], reason: nil}
  end

  test "a delayed cast and a timer reach the singleton from no test: the whole suite",
       context do
    assert %{selection: :suite, tests: :all, reason: cast} =
             selection(
               context,
               GenserverApp.Counter,
               {:handle_cast, 2},
               :arithmetic,
               "state.total - -n"
             )

    assert cast == "it runs outside any test: a cast to GenserverApp.Counter"

    assert %{selection: :suite, tests: :all, reason: timer} =
             selection(
               context,
               GenserverApp.Counter,
               {:handle_info, 2},
               :arithmetic,
               "state.ticks + 1"
             )

    assert timer ==
             "it runs outside any test: a message to GenserverApp.Counter " <>
               "(a timer, a broadcast or another)"
  end

  test "a Registry broadcast reaches the subscriber from no test: the whole suite", context do
    assert %{selection: :suite, tests: :all, reason: reason} =
             selection(
               context,
               GenserverApp.Listener,
               {:handle_info, 2},
               :arithmetic,
               "total + n"
             )

    assert reason ==
             "it runs outside any test: a message to GenserverApp.Listener " <>
               "(a timer, a broadcast or another)"
  end

  test "code run from setup_all or on_exit runs its whole test file", context do
    for {function, operator, original} <- [
          {{:banner, 1}, :string_call, "String.upcase(title)"},
          {{:footer, 1}, :arithmetic, "count + 1"}
        ] do
      assert %{selection: :file, tests: @format_tests, reason: reason} =
               selection(context, GenserverApp.Format, function, operator, original)

      assert reason =~ "outside any single test in #{@format_file}"
    end
  end

  test "a test's own hits select only that test", context do
    assert %{
             selection: :tests,
             tests: [{GenserverApp.FormatTest, :"test label signs a positive number"}]
           } =
             selection(context, GenserverApp.Format, {:label, 1}, :string, ~s("+"))
  end

  test "a value built while the app starts is in the boot set", context do
    for {function, operator, original} <- [
          {{:build, 1}, :string, ~s("hello, ")},
          {{:init, 1}, :convention, "{:ok, nil}"}
        ] do
      assert %{selection: :boot, tests: :all} =
               selection(context, GenserverApp.Greeter, function, operator, original)
    end
  end

  test "a site no test reaches has no coverage", context do
    assert selection(context, GenserverApp.Format, {:unused, 1}, :arithmetic, "x * 2") ==
             %{selection: :none, tests: [], reason: "no test runs it"}
  end

  test "probing twice gives the same hits", context do
    files = Coverage.inventory(context.info.tests)
    {:ok, again} = Probe.run(context.opts[:workers], files)
    hits = fn probed -> Map.new(probed, fn {file, result} -> {file, result.hits} end) end
    assert hits.(again) == hits.(context.coverage.probed)
  end

  test "with the index, only the test files whose inputs changed are probed again", context do
    opts = Keyword.put(context.opts, :index, context.coverage.index)

    assert {:ok, %{stale: {:files, stale}, probed: probed, selections: selections}} =
             Coverage.run(context.build.mutants, opts)

    assert stale == %{} and probed == %{}
    assert selections == context.coverage.selections

    current = opts[:current]
    changed = put_in(current.tests[@counter_file], "edited")

    assert {:ok, %{stale: {:files, stale}, probed: probed, selections: selections}} =
             Coverage.run(context.build.mutants, Keyword.put(opts, :current, changed))

    assert stale == %{@counter_file => "the test file changed"}
    assert Map.keys(probed) == [@counter_file]
    assert selections == context.coverage.selections
  end

  test "the boot lane kills a mutant that stops the app from starting, " <>
         "and runs the suite with one that does not",
       context do
    tests = context.info.tests |> Map.keys() |> Enum.sort()
    lane = [tests: tests, worker: context.worker_opts]
    stopping = mutant(context, GenserverApp.Greeter, {:init, 1}, :convention, "{:ok, nil}")

    assert {:killed, :boot, message} = BootLane.run(stopping.switch, lane)
    assert message =~ "worker boot failed to boot (start)"

    wrong = mutant(context, GenserverApp.Greeter, {:build, 1}, :string, ~s("hello, "))

    assert {:ran, %{status: :ok, counts: %{failed: 1}, outcomes: outcomes}} =
             BootLane.run(wrong.switch, lane)

    assert [{GenserverApp.GreeterTest, :"test the greeting is built at boot"}] =
             for(%{state: :failed, id: id} <- outcomes, do: id)
  end
end
