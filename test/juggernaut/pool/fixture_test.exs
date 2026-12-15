defmodule Juggernaut.Pool.FixtureTest do
  @moduledoc """
  The warm pool on a real sandbox: `plain_lib` with the `pool_extras` files laid over it,
  built once by `Juggernaut.Schemata.build/3` (metamutants compiled by Mix), then booted
  in `:peer` workers. Each test starts its own pool.
  """
  use Juggernaut.IntegrationCase, async: false

  alias Juggernaut.Coverage.Probe
  alias Juggernaut.FixtureProject
  alias Juggernaut.Pool
  alias Juggernaut.Pool.Baseline
  alias Juggernaut.Pool.Worker
  alias Juggernaut.PoolHelpers
  alias Juggernaut.Schemata
  alias Juggernaut.SchemataHelpers

  @moduletag :tmp
  @moduletag timeout: 600_000

  @files ~w(lib/plain_lib/query.ex lib/plain_lib/core.ex lib/plain_lib/text.ex lib/plain_lib/lookup.ex)
  @config [raw_calls: [{PlainLib.Query, :where}]]
  @core [
    {PlainLib.CoreTest, :"test clamp keeps a value inside the bounds"},
    {PlainLib.CoreTest, :"test limit"},
    {PlainLib.CoreTest, :"test sign names the sign"}
  ]
  @text [
    {PlainLib.TextTest, :"test shout ends with an exclamation mark"},
    {PlainLib.TextTest, :"test words returns a list"}
  ]
  @mode {PlainLib.PoolModeTest, :"test follows the pool mode"}
  @leak {PlainLib.PoolLeakTest, :"test leaks a named process"}
  @changes {PlainLib.PoolStateTest, :"test changes the environment"}
  @pristine {PlainLib.PoolStateTest, :"test sees the environment as it was at boot"}
  @writes {PlainLib.PoolWriteTest, :"test writes a file under its working directory"}
  @lasting {PlainLib.PoolLastingTest, :"test starts a pool on first use"}

  setup_all do
    repo = Path.expand("../../..", __DIR__)
    root = FixtureProject.path("fixture_pool_root")
    File.rm_rf!(root)
    File.mkdir_p!(root)
    SchemataHelpers.copy_fixture("plain_lib", root)
    File.cp_r!(Path.expand("../../fixtures/pool_extras/lib", __DIR__), Path.join(root, "lib"))
    File.cp_r!(Path.expand("../../fixtures/pool_extras/test", __DIR__), Path.join(root, "test"))
    mix = root |> Path.join("mix.exs") |> File.read!()
    File.write!(Path.join(root, "mix.exs"), String.replace(mix, ~s("../../.."), inspect(repo)))
    File.cp!(Path.join(repo, "mix.lock"), Path.join(root, "mix.lock"))

    cover = PoolHelpers.cover_root!("plain_lib")
    on_exit(fn -> PoolHelpers.import_cover(cover) end)

    sandbox = FixtureProject.path("fixture_sandbox/pool_lib")
    inputs = SchemataHelpers.inputs(root, @files, @config)

    {:ok, build} =
      Schemata.build(root, inputs, sandbox: sandbox, deps_path: Mix.Project.deps_path())

    core = for %{file: "lib/plain_lib/core.ex", switch: switch} <- build.mutants, do: switch
    %{root: root, sandbox: sandbox, core_switches: core, cover: cover}
  end

  defp pool(context, opts \\ []) do
    opts =
      Keyword.merge(
        [size: 2, sandbox: context.sandbox] ++ PoolHelpers.cover_opts(context.cover),
        opts
      )

    pool = start_supervised!({Pool, opts}, id: make_ref())
    {pool, Pool.await(pool)}
  end

  defp job(ids, opts \\ []), do: Map.merge(%{only_test_ids: MapSet.new(ids)}, Map.new(opts))

  defp run!(worker, job, deadline \\ 30_000) do
    {:ok, result} = Worker.run(worker, job, deadline)
    result
  end

  defp states(result), do: Map.new(result.outcomes, &{&1.id, &1.state})

  defp failures(result) do
    for %{state: :failed, id: id, failure: failure} <- result.outcomes,
        into: %{},
        do: {id, {failure.kind, failure.exception}}
  end

  defp beams(sandbox) do
    for beam <- Path.wildcard(Path.join(sandbox, "_build/test/lib/plain_lib/ebin/*.beam")),
        into: %{},
        do: {beam, File.stat!(beam).mtime}
  end

  test "workers boot with their own partition, and the boot compiles nothing", context do
    before = beams(context.sandbox)

    {pool, {:ok, infos}} =
      pool(context, controller_env: %{"MIX_TEST_PARTITION" => "_ci"})

    assert infos[1].env == %{"MIX_TEST_PARTITION" => "_ci_jg1"}
    assert infos[2].env == %{"MIX_TEST_PARTITION" => "_ci_jg2"}
    assert infos[1].databases == []
    assert Map.keys(infos[1].clocks) |> Enum.sort() == [:project, :ready, :setup, :start, :tests]

    assert %{file: "test/plain_lib/core_test.exs", line: line, excluded?: false} =
             infos[1].tests[hd(@core)]

    assert is_integer(line)
    # plain_lib's and pool_extras' 11 tests, the 48 of pool_order_test.exs and the 2 of
    # pool_inflight_test.exs.
    assert map_size(infos[1].tests) == 61
    # What the test files compile in from the project, traced as they load (HOL-183).
    assert infos[1].compile.graph == %{
             "test/plain_lib/pool_mode_test.exs" => %{"lib/plain_lib/core.ex" => "export"}
           }

    assert infos[1].compile.externals == %{}
    assert beams(context.sandbox) == before
    assert [{1, _}, {2, _}] = Pool.workers(pool)
  end

  test "the baseline proves every worker and records durations", context do
    {pool, {:ok, _infos}} = pool(context)
    tests = @core ++ @text ++ [@mode, @pristine]

    assert {:ok, %{durations: durations, shards: shards}} =
             Baseline.run(Pool.workers(pool), tests)

    assert Enum.sort(Map.keys(durations)) == Enum.sort(tests)
    assert [%{worker: 1, tests: a}, %{worker: 2, tests: b}] = shards
    assert a + b == length(tests) and a > 0 and b > 0
    assert Enum.all?(shards, &(&1.counts.failed == 0 and &1.drift == []))
  end

  test "with one test, every worker still runs a shard", context do
    {pool, {:ok, _infos}} = pool(context)

    assert {:ok, %{shards: [%{tests: 1}, %{tests: 1}]}} =
             Baseline.run(Pool.workers(pool), [hd(@core)])
  end

  test "500 alternating killing and passing jobs per worker match a cold run, " <>
         "with no drift and bounded memory",
       context do
    {pool, {:ok, _infos}} = pool(context)
    [{_, first}, {_, second}] = Pool.workers(pool)
    selection = @core ++ @text

    # The cold run: the first job on a freshly booted worker, before any other job.
    cold_pass = run!(first, job(selection, switch: 0))

    {killer, cold_kill} =
      Enum.find_value(context.core_switches, fn switch ->
        result = run!(first, job(selection, switch: switch))
        if result.counts.failed > 0, do: {switch, result}
      end)

    # What the killer kills, cold: every selected test run, none stopped at max_failures.
    killed = failures(run!(first, job(selection, switch: killer, max_failures: :infinity)))

    assert cold_pass.counts == %{selected: 5, run: 5, failed: 0, excluded: 0, skipped: 0}
    assert cold_kill.max_failures?
    assert [cold_failure] = Map.to_list(failures(cold_kill))
    assert cold_failure in killed
    assert run!(second, job(selection, switch: 0)).counts.failed == 0

    results =
      [first, second]
      |> Task.async_stream(
        fn worker ->
          for n <- 1..500 do
            switch = if rem(n, 2) == 1, do: killer, else: 0
            {switch, run!(worker, job(selection, switch: switch, seed: n))}
          end
        end,
        timeout: :infinity
      )
      |> Enum.flat_map(fn {:ok, runs} -> runs end)

    assert length(results) == 1_000

    for {switch, result} <- results do
      assert result.status == :ok
      assert result.drift == []

      if switch == 0 do
        assert states(result) == states(cold_pass)
      else
        assert result.counts.failed == 1
        assert result.max_failures?
        assert Enum.all?(result.outcomes, &(&1.state in [:passed, :failed]))
        # The same kill as cold: a test the killer kills, failing the same way, and no
        # test it kills passing.
        assert [failure] = Map.to_list(failures(result))
        assert failure in killed

        for %{id: id, state: :passed} <- result.outcomes,
            do: refute(Map.has_key?(killed, id))
      end
    end

    for worker <- [first, second], do: assert(Worker.stats(worker).recycles == [])

    # Bounded: after the first jobs (which load the code the failures format with), neither
    # memory nor the atom table grows with the number of jobs.
    for runs <- Enum.chunk_every(results, 500) do
      settled = runs |> Enum.at(19) |> elem(1)

      for {_switch, result} <- Enum.take(runs, -10) do
        assert result.atoms == settled.atoms
        assert result.memory < settled.memory + 20_000_000
      end
    end
  end

  test "fewer of a run's tests, with its seed, run in the run's order in each module", context do
    # What a kill's narrowed control relies on (`Juggernaut.Runner.control_runs/1`, E5-1):
    # ExUnit shuffles a module's whole test list with the seed before dropping the tests
    # not selected, so dropping tests never reorders the rest.
    {pool, {:ok, _infos}} = pool(context, size: 1)
    [{_, worker}] = Pool.workers(pool)
    by_module = fn ids -> Enum.group_by(ids, &elem(&1, 0)) end
    ids = fn result -> Enum.map(result.outcomes, & &1.id) end

    orders =
      for seed <- 1..20 do
        full = run!(worker, job(@core ++ @text, seed: seed, max_failures: :infinity))
        order = ids.(full)
        # Each module without the test it ran first: what a kill's run that stopped there
        # would not have reported, the other way round.
        kept = order |> by_module.() |> Enum.flat_map(fn {_module, [_first | rest]} -> rest end)
        narrowed = run!(worker, job(kept, seed: seed, max_failures: :infinity))

        assert narrowed.status == :ok and narrowed.counts.failed == 0
        assert by_module.(ids.(narrowed)) == by_module.(Enum.filter(order, &(&1 in kept)))
        order
      end

    # The seeds do shuffle: a subset shuffled again would have shown up above.
    assert orders |> Enum.map(by_module) |> Enum.uniq() |> length() > 1
  end

  test "the tests a run reached, of more than 32 in sync modules, run again in its order",
       context do
    # A kill's narrowed control (E5-1) replays the tests its run reported: a prefix of that
    # run. Sync modules run in the order ExUnit is given them, which must not follow a
    # large MapSet's hash order.
    {pool, {:ok, _infos}} = pool(context, size: 1)
    [{_, worker}] = Pool.workers(pool)
    ids = fn result -> Enum.map(result.outcomes, & &1.id) end

    order_tests =
      for name <- ~w(Alpha Beta Delta Epsilon Eta Gamma Theta Zeta),
          n <- 1..6,
          do: {Module.concat(PlainLib, "PoolOrder#{name}Test"), :"test order #{n}"}

    for seed <- 1..3 do
      full = run!(worker, job(order_tests, seed: seed, max_failures: :infinity))
      order = ids.(full)
      assert length(order) == 48

      for reached <- [12, 25, 40] do
        prefix = Enum.take(order, reached)
        narrowed = run!(worker, job(prefix, seed: seed, max_failures: :infinity))
        assert narrowed.status == :ok and narrowed.counts.failed == 0
        assert ids.(narrowed) == prefix
      end
    end
  end

  test "a test still running when max_failures stops the run is unfinished, and controlled",
       context do
    # ExUnit does not report a test that finishes after max_failures was reached; it ran
    # with the mutant on, so a kill's narrowed control must replay it (DESIGN.md §10.8).
    {pool, {:ok, _infos}} = pool(context, size: 1, templates: [{"JG_POOL_MODE", "fail"}])
    [{_, worker}] = Pool.workers(pool)
    slow = {PlainLib.PoolInflightSlowTest, :"test is still running when the run stops"}
    fails = {PlainLib.PoolInflightFailTest, :"test fails while the slow test runs"}

    result = run!(worker, job([slow, fails], max_failures: 1))

    assert result.status == :ok and result.max_failures?
    assert Enum.map(result.outcomes, &{&1.id, &1.state}) == [{fails, :failed}]
    assert result.unfinished == [slow]
    assert Juggernaut.Runner.control_runs([{[slow, fails], result}]) == [[slow, fails]]
  end

  test "only_test_ids as a list, or unknown tests, are harness errors", context do
    {pool, {:ok, _infos}} = pool(context, size: 1)
    [{_, worker}] = Pool.workers(pool)

    listed = run!(worker, %{only_test_ids: @core})
    assert listed.status == :harness_error
    assert listed.message =~ "only_test_ids must be a MapSet"

    unknown = run!(worker, job([{PlainLib.CoreTest, :"test nothing"}]))
    assert unknown.status == :harness_error
    assert unknown.message =~ "unknown tests"

    assert run!(worker, job(@core)).status == :ok
  end

  test "app env, OS env and the project's persistent terms are put back", context do
    {pool, {:ok, _infos}} = pool(context, size: 1)
    [{_, worker}] = Pool.workers(pool)

    changed = run!(worker, job([@changes]))
    assert changed.counts.failed == 0
    assert {:plain_lib, :jg_changed} in changed.restored.app_env
    assert {:logger, :jg_changed} in changed.restored.app_env
    assert "JG_POOL_ADDED" in changed.restored.os_env
    assert changed.restored.terms == [{PlainLib.Core, :jg_cached}]
    assert changed.drift == []

    assert run!(worker, job([@pristine])).counts.failed == 0
    assert Worker.stats(worker).recycles == []
  end

  test "a leaked named process recycles the worker", context do
    {pool, {:ok, _infos}} = pool(context, size: 1)
    [{_, worker}] = Pool.workers(pool)

    leaked = run!(worker, job([@leak]))
    assert leaked.status == :ok
    assert Enum.any?(leaked.drift, &(&1 =~ "registered names drifted: added [:jg_leaked]"))

    assert [%{after_job: 1, reason: "drift: " <> _}] = Worker.stats(worker).recycles
    # A fresh peer: the name is free again.
    assert run!(worker, job([@leak])).counts.failed == 0
  end

  @tag :capture_log
  test "a peer that halts or hangs is reported and recycled", context do
    {pool, {:ok, _infos}} =
      pool(context, size: 1, templates: [{"JG_POOL_MODE", "halt"}])

    [{_, worker}] = Pool.workers(pool)
    assert %{status: :down} = run!(worker, job([@mode]))
    assert [%{reason: "the peer died during the job: " <> _}] = Worker.stats(worker).recycles
    assert run!(worker, job(@core)).status == :ok

    {pool, {:ok, _infos}} = pool(context, size: 1, templates: [{"JG_POOL_MODE", "hang"}])
    [{_, worker}] = Pool.workers(pool)
    # The peer is asked which tests it was running before it is stopped.
    assert Map.delete(run!(worker, job([@mode]), 500), :vm) ==
             %{
               status: :timeout,
               running: [@mode],
               running_modules: [PlainLib.PoolModeTest],
               cold: true
             }

    assert [%{reason: "the job passed its deadline"}] = Worker.stats(worker).recycles
    assert run!(worker, job(@core)).status == :ok

    # A probe job that hangs names the test that hung, not only its file.
    file = "test/plain_lib/pool_mode_test.exs"

    assert {:error, %Juggernaut.Error{category: "probe", retry: true} = error} =
             Probe.run([{1, worker}], %{file => [@mode]}, timeout_ms: 500)

    assert error.message ==
             "the coverage probe failed on #{file} (worker 1): the probe job passed its " <>
               ~s(deadline while running [{PlainLib.PoolModeTest, :"test follows the pool mode"}])

    assert error.details.running == [inspect(@mode)]
  end

  test "a baseline that drifts is run again on the fresh peer, and drift again fails it",
       context do
    {pool, {:ok, _infos}} = pool(context, size: 1)
    [{_, worker}] = workers = Pool.workers(pool)

    assert {:error, %Juggernaut.Error{type: :infrastructure, message: message}} =
             Baseline.run(workers, [@leak])

    assert message =~
             "the baseline drifts on a fresh worker: worker 1, after the 1 tests of " <>
               "[PlainLib.PoolLeakTest]: "

    assert message =~ "registered names drifted: added [:jg_leaked]"

    # HOL-216: the module whose tests leave the state is named, from a run of its own.
    assert message =~
             "Run on a fresh worker one test module at a time, PlainLib.PoolLeakTest left " <>
               "it: registered names drifted: added [:jg_leaked]"

    # Every run drifted, so each recycled the worker: each later one ran on a fresh peer.
    assert [%{after_job: 1}, %{after_job: 2}, %{after_job: 3}] = Worker.stats(worker).recycles
  end

  test "a pool a test starts under a lasting supervisor is drift that names the " <>
         "supervisor, until it is listed in lasting_supervisors",
       context do
    {pool, {:ok, _infos}} = pool(context, size: 1)
    workers = Pool.workers(pool)

    assert {:error, %Juggernaut.Error{message: message}} = Baseline.run(workers, [@lasting])
    assert message =~ "after the 1 tests of [PlainLib.PoolLastingTest]"
    assert message =~ "registered names drifted: added [:jg_lasting_pool]"
    assert message =~ "the new state is under [:jg_lasting_pools]"

    {pool, {:ok, _infos}} = pool(context, size: 1, boot: %{lasting: [:jg_lasting_pools]})
    [{_, worker}] = workers = Pool.workers(pool)

    assert {:ok, %{shards: [%{drift: []}]}} = Baseline.run(workers, [@lasting])
    # The pool lasts on the worker: a survivor found there would run again on a fresh one.
    assert %{drift: [], lasting: [reason]} = run!(worker, job(@core))

    assert reason ==
             "processes under lasting supervisor :jg_lasting_pools: 1 at boot, 2 now (a " <>
               "survivor is rechecked on a fresh worker by design, as such state can spare a " <>
               "mutant: one reboot per survivor; see lasting_supervisors)"

    assert Worker.stats(worker).recycles == []
  end

  test "a failing or flaky baseline is an infrastructure error", context do
    {pool, {:ok, _infos}} = pool(context, templates: [{"JG_POOL_MODE", "fail"}])

    assert {:error, %Juggernaut.Error{type: :infrastructure, message: message}} =
             Baseline.run(Pool.workers(pool), [@mode | @core])

    assert message =~ "tests fail with every mutant off"
    assert message =~ "PoolModeTest"

    # What the failing test wrote itself goes with its failure, into the probe's error.
    [{_, worker} | _] = Pool.workers(pool)
    failed = run!(worker, job([@mode]))
    noise = "fatal: not a git repository (or any of the parent directories): .git\n"
    assert [%{failure: %{output: ^noise}}] = failed.outcomes

    file = "test/plain_lib/pool_mode_test.exs"
    assert {:error, error} = Probe.run([{1, worker}], %{file => [@mode]})

    assert [%{output: ^noise, message: "** (ExUnit.AssertionError)" <> _}] =
             error.details.failures

    assert error.message =~ "it wrote: fatal: not a git repository"

    flaky = Path.join(context.tmp_dir, "flaky_{worker}")

    {pool, {:ok, _infos}} =
      pool(context, templates: [{"JG_POOL_MODE", "flaky"}, {"JG_FLAKY_FILE", flaky}])

    assert {:error, %Juggernaut.Error{message: message}} =
             Baseline.run(Pool.workers(pool), [@mode | @core])

    assert message =~ "flaky baseline"
  end

  test "a setup step that keeps failing is retried, then fails the boot", context do
    attempts = Path.join(context.tmp_dir, "attempts")

    {_pool, result} =
      pool(context,
        size: 1,
        templates: [{"JG_ATTEMPTS_FILE", attempts}],
        boot: %{setup: ["jg.attempt"], retries: 4, backoff_ms: 1}
      )

    assert {:error, %Juggernaut.Error{type: :infrastructure, message: message, details: details}} =
             result

    assert message =~ "worker 1 failed to boot (setup)"
    assert message =~ "jg.attempt failed after 5 attempts: jg.attempt fails on purpose"
    assert details.stage == :setup
    assert attempts |> File.read!() |> String.split("\n", trim: true) |> length() == 5
  end

  test "a canary that fails recycles the worker; one that passes does not", context do
    {pool, {:ok, _infos}} =
      pool(context,
        size: 1,
        templates: [{"JG_POOL_MODE", "fail"}],
        canary: job([@mode]),
        canary_every: 2
      )

    [{_, worker}] = Pool.workers(pool)
    for _n <- 1..2, do: assert(run!(worker, job(@core)).status == :ok)

    assert [%{after_job: 2, reason: "the canary job failed: " <> _}] =
             Worker.stats(worker).recycles

    assert Worker.set_canary(worker, job(@core)) == :ok
    for _n <- 1..2, do: assert(run!(worker, job(@core)).status == :ok)
    assert length(Worker.stats(worker).recycles) == 1
  end

  test "a job that writes under its working directory writes into the sandbox, never the project",
       context do
    written = "jg_written_by_job.txt"
    File.rm(Path.join(context.sandbox, written))
    {pool, {:ok, _infos}} = pool(context, size: 1)
    [{_index, worker}] = Pool.workers(pool)

    assert %{run: 1, failed: 0} = run!(worker, job([@writes])).counts
    assert File.read!(Path.join(context.sandbox, written)) == Path.expand(context.sandbox)
    refute File.exists?(Path.join(context.root, written))
    refute File.exists?(Path.join(File.cwd!(), written))
  end

  describe "spares" do
    test "a worker that recycled boots its next recycles from a parked spare", context do
      {pool, {:ok, _infos}} = pool(context, size: 1, spare: :after_recycle)
      [{_, worker}] = Pool.workers(pool)
      assert Worker.stats(worker).spare == nil

      # The first recycle boots inline, then a spare parks; the second boots from it.
      for _n <- 1..2 do
        leaked = run!(worker, job([@leak]))
        assert Enum.any?(leaked.drift, &(&1 =~ "registered names drifted"))
      end

      stats = Worker.stats(worker)
      assert length(stats.recycles) == 2
      assert stats.boots == 3
      assert stats.spare_boots == 1
      assert stats.spare in [:parking, :parked]

      assert Map.keys(stats.info.clocks) |> Enum.sort() == [
               :project,
               :ready,
               :setup,
               :start,
               :tests
             ]

      # A peer booted from the spare is as fresh as any: the name is free, the state is boot's.
      assert run!(worker, job([@leak])).counts.failed == 0
      assert run!(worker, job([@changes])).counts.failed == 0
      assert run!(worker, job([@pristine])).counts.failed == 0
    end

    test "a reload replaces the spare, which loaded the project before the beams changed",
         context do
      {pool, {:ok, _infos}} = pool(context, size: 1, spare: :always)
      [{_, worker}] = Pool.workers(pool)
      assert Worker.stats(worker).spare in [:parking, :parked]
      assert Worker.reload(worker) == :ok
      assert Worker.stats(worker).spare in [:parking, :parked]
      assert Worker.recycle(worker, "test") == :ok
      assert %{boots: 2, spare_boots: 1} = Worker.stats(worker)
      assert run!(worker, job(@core)).counts.failed == 0
    end
  end

  describe "held workers" do
    defp held(context, opts) do
      opts =
        [index: :boot, sandbox: context.sandbox, hold: true, spare: :always] ++
          PoolHelpers.cover_opts(context.cover) ++ opts

      start_supervised!({Worker, opts}, id: make_ref())
    end

    test "park nothing past the project until a reboot, then boot from the spare each time",
         %{tmp_dir: dir} = context do
      attempts = Path.join(dir, "attempts")

      worker =
        held(context,
          env: [{"JG_ATTEMPTS_FILE", attempts}],
          boot: %{setup: ["jg.attempt"], retries: 0, backoff_ms: 1}
        )

      assert %{info: nil, boots: 0, spare: spare} = Worker.stats(worker)
      assert spare in [:parking, :parked]

      # The spare parks without its setup step; each reboot runs it (and fails it), and the
      # worker stays held for the next.
      for n <- 1..2 do
        assert {:error, %Juggernaut.Error{details: %{stage: :setup}}} =
                 Worker.reboot(worker, %{switch: 0})

        assert attempts |> File.read!() |> String.split("\n", trim: true) |> length() == n
      end

      assert %{spare_boots: 2, info: nil} = Worker.stats(worker)
    end

    test "a reboot turns its switch on before the app starts and marks the progress file",
         %{tmp_dir: dir} = context do
      worker = held(context, [])
      [switch | _] = context.core_switches
      progress = Path.join(dir, "progress")

      assert {:ok, info} = Worker.reboot(worker, %{switch: switch, progress: progress})
      assert File.read!(progress) == "switched"
      assert info.boot_sites == []
      assert Map.keys(info.clocks) |> Enum.sort() == [:project, :ready, :setup, :start, :tests]
      assert run!(worker, job(@core, switch: switch)).status == :ok

      assert Worker.retire(worker) == :ok
      assert {:ok, _info} = Worker.reboot(worker, %{switch: 0})
      assert %{failed: 0} = run!(worker, job(@core)).counts
      assert %{boots: 2, spare_boots: 2} = Worker.stats(worker)
    end
  end

  describe "test files left for later" do
    defp lazy(context) do
      opts =
        [index: :boot, sandbox: context.sandbox, hold: true, spare: :never] ++
          PoolHelpers.cover_opts(context.cover)

      start_supervised!({Worker, opts}, id: make_ref())
    end

    test "a boot loads only the given files, and a job that asks loads the rest first",
         context do
      worker = lazy(context)

      assert {:ok, info} =
               Worker.reboot(worker, %{switch: 0, test_files: ["test/plain_lib/core_test.exs"]})

      assert info.tests |> Map.values() |> Enum.map(& &1.file) |> Enum.uniq() ==
               ["test/plain_lib/core_test.exs"]

      # A test of a file not loaded is unknown until a job loads the rest.
      assert %{status: :harness_error, message: "the job selects unknown tests" <> _} =
               run!(worker, job(@text))

      assert %{status: :ok, counts: %{failed: 0, run: 2}} =
               run!(worker, job(@text, load_pending: true))

      # Loaded once: a later job finds every test, and the loaded files' modules ran
      # exactly as selected.
      assert %{status: :ok, counts: %{failed: 0, run: 4}} =
               run!(worker, job(@core ++ [@mode], load_pending: true))
    end

    test "a file that fails to load gives a load error, and no test runs", context do
      broken = Path.join(context.sandbox, "test/plain_lib/zz_broken_test.exs")
      File.write!(broken, "defmodule PlainLib.BrokenTest do\n  raise \"broken\"\nend\n")
      on_exit(fn -> File.rm(broken) end)
      worker = lazy(context)

      assert {:ok, _info} =
               Worker.reboot(worker, %{switch: 0, test_files: ["test/plain_lib/core_test.exs"]})

      assert %{status: :load_error, message: "test files failed to load: " <> _, outcomes: []} =
               run!(worker, job(@core, load_pending: true))
    end
  end
end
