defmodule Juggernaut.Engine.PipelineTest do
  @moduledoc """
  `Juggernaut.Engine.run/1` and `check/1` from end to end in this process, with the
  compile, the pool and the jobs replaced by `Juggernaut.FakeHarness` (HOL-142): what the
  engine decides from what its harness reports. The fixture tests run the same pipeline
  on real projects and real workers.
  """
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Cache.Footprint
  alias Juggernaut.Config
  alias Juggernaut.Coverage.Index
  alias Juggernaut.Engine
  alias Juggernaut.Error
  alias Juggernaut.FakeHarness
  alias Juggernaut.Phase
  alias Juggernaut.Plan.Git
  alias Juggernaut.Result
  alias Juggernaut.Run
  alias Juggernaut.Sandbox.Watch
  alias Juggernaut.Store
  alias Juggernaut.Store.History
  alias Juggernaut.Store.Layout
  alias Juggernaut.Store.Lock
  alias Juggernaut.Store.Runs
  alias Juggernaut.Store.Unfinished
  alias Juggernaut.Telemetry
  alias Juggernaut.TestRef
  alias Juggernaut.Triage
  alias Juggernaut.View
  alias Juggernaut.WarmSafe

  @moduletag :tmp

  @demo """
  defmodule Demo do
    def sign(n) when n > 0, do: :positive
    def sign(_n), do: :other
  end
  """

  @test_file """
  defmodule DemoTest do
    use ExUnit.Case
    test "sign", do: assert(Demo.sign(1) == :positive)
  end
  """

  @mix_exs """
  defmodule Demo.MixProject do
    use Mix.Project
    def project, do: [app: :demo, version: "0.1.0"]
  end
  """

  defp git!(dir, args) do
    {out, 0} =
      System.cmd("git", ["-c", "user.email=t@t", "-c", "user.name=t" | args],
        cd: dir,
        stderr_to_stdout: true
      )

    out
  end

  defp project(dir, config \\ "[core: [Demo]]") do
    for {path, source} <- [
          {"lib/demo.ex", @demo},
          {"test/demo_test.exs", @test_file},
          {"mix.exs", @mix_exs},
          {"mix.lock", "%{}\n"},
          {".juggernaut.exs", config},
          {".gitignore", "/_build/\n/deps/\n"}
        ] do
      File.mkdir_p!(Path.dirname(Path.join(dir, path)))
      File.write!(Path.join(dir, path), source)
    end

    git!(dir, ["init", "-q", "-b", "main"])
    git!(dir, ["add", "."])
    git!(dir, ["commit", "-q", "-m", "init"])
    {:ok, config} = Config.load(dir, %{})
    config
  end

  defp request(dir, config, extra \\ %{}) do
    me = self()

    Map.merge(
      %{
        root: dir,
        config: config,
        lane: :gate,
        scope: %{kind: :files, ref: nil, files: ["lib/demo.ex"]},
        env: %{},
        seed: 7,
        harness: FakeHarness,
        on_event: &send(me, {:event, &1})
      },
      extra
    )
  end

  defp events do
    receive do
      {:event, event} -> [event | events()]
    after
      0 -> []
    end
  end

  defp event_names(events), do: Enum.map(events, &elem(&1, 0))

  defp statuses(run), do: run.results |> Map.values() |> Enum.map(& &1.status) |> Enum.uniq()

  defp phase_names(run), do: Enum.map(run.phases, & &1.name)

  defp calls(name), do: for({^name, args} <- FakeHarness.calls(), do: args)

  defp one_call(name) do
    assert [args] = calls(name)
    args
  end

  defp jobs_opts do
    [[_jobs, _workers, opts] | _] = calls(:run_jobs)
    opts
  end

  defp attach_telemetry(events) do
    id = "pipeline-#{System.unique_integer([:positive])}"
    me = self()

    :telemetry.attach_many(
      id,
      events,
      fn name, measurements, meta, _ -> send(me, {:telemetry, name, measurements, meta}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)
  end

  defp telemetry(name, run_id) do
    receive do
      {:telemetry, ^name, measurements, %{run_id: ^run_id} = meta} ->
        [{measurements, meta} | telemetry(name, run_id)]
    after
      0 -> []
    end
  end

  describe "a gate run whose jobs all kill" do
    setup %{tmp_dir: dir} do
      config = project(dir)
      FakeHarness.script()
      {:ok, run} = Engine.run(request(dir, config))
      %{config: config, run: run, events: events()}
    end

    test "passes, every mutant killed, in its phases", %{run: run} do
      assert run.summary.verdict == :pass
      assert run.summary.exit_code == 0
      assert statuses(run) == [:killed]
      assert run.mutants != []
      assert map_size(run.results) == length(run.mutants)
      assert run.workers == 1
      assert run.lane == :gate
      assert run.seed == 7
      assert run.scope.kind == :files
      assert run.recycles == []
      assert %DateTime{} = run.finished_at
      assert run.summary.error == nil

      assert phase_names(run) ==
               [:prepare, :plan, :mutate, :compile, :pool_boot, :probe, :mutants, :cache, :report]

      assert [%Phase{name: :prepare, started_ms: 0} | _] = run.phases
      starts = Enum.map(run.phases, & &1.started_ms)
      assert starts == Enum.sort(starts)
    end

    test "starts its own pool, runs the harness in order and stops the pool", %{
      tmp_dir: dir,
      run: run
    } do
      assert FakeHarness.call_names() ==
               [:build, :start_pool, :await, :workers, :stats, :coverage, :baseline, :run_jobs] ++
                 [:reconfirm, :stats, :stop_pool, :compile_inputs]

      [root, inputs, opts] = one_call(:build)
      assert root == dir
      assert [%{file: "lib/demo.ex", source: @demo, mutants: mutants}] = inputs
      assert length(mutants) == length(run.mutants)
      assert opts[:sandbox] == Path.join(dir, "_build/juggernaut/sandbox")
      assert opts[:deps_path] == Path.join(dir, "deps")
      assert opts[:paths] == ["lib"]
      # The compile budget of poison isolation is the config's `bisect`.
      assert opts[:bisect] == run_config(dir).bisect
      assert opts[:bisect_file] == run_config(dir).bisect_file
      # Review C-1: the build is keyed on what code may read while it compiles.
      assert opts[:build_key] =~ ~r/\A[0-9a-f]{64}\z/

      [pool_opts] = one_call(:start_pool)
      assert pool_opts[:size] >= 1
      assert pool_opts[:controller_env] == %{}
      assert pool_opts[:sandbox] == Path.join(dir, "_build/juggernaut/sandbox")
      assert pool_opts[:boot].setup == run_config(dir).worker_setup
      assert [:fake_pool] = one_call(:stop_pool)

      [_mutants, coverage_opts] = one_call(:coverage)
      assert coverage_opts[:workers] == [{1, :fake_worker}]
      assert coverage_opts[:seed] == 7
      assert coverage_opts[:info] == FakeHarness.info()
      assert coverage_opts[:index] == nil

      [workers, tests, baseline_opts] = one_call(:baseline)
      assert workers == [{1, :fake_worker}]
      assert tests == [FakeHarness.test_id()]
      assert baseline_opts == [seed: 7, inventory: FakeHarness.info().tests]
    end

    test "gives the jobs the run's options: control on, footprints measured", %{run: run} do
      [jobs, workers, opts] = one_call(:run_jobs)
      assert length(jobs) == length(run.mutants)
      assert workers == [{1, :fake_worker}]
      assert opts[:inventory] == FakeHarness.info().tests
      assert opts[:seed] == 7
      assert opts[:control?] == true
      assert opts[:footprint?] == true
      assert opts[:max_mutants] == nil
      assert opts[:budget_ms] == nil
      assert opts[:fail_fast] == nil
      assert is_function(opts[:on_result], 1)
    end

    test "writes the cache and records the run and its history line", %{tmp_dir: dir, run: run} do
      assert run.summary.cache_written == %{
               written: true,
               entries: length(run.mutants),
               reason: nil
             }

      assert run.summary.reused.miss == %{
               globals: "nothing has been cached yet",
               mutants: %{new: length(run.mutants)},
               unkeyed: []
             }

      store = Store.root(dir)
      assert {:ok, %Run{id: id}} = Runs.load_scored(store)
      assert id == run.id

      assert [%{"run_id" => ^id}] =
               History.read(store).records |> Enum.map(&Map.take(&1, ["run_id"]))

      refute File.exists?(Layout.lock_file(store))
    end

    test "reads the compile-time inputs of the sandbox to write the cache (HOL-183)", %{
      tmp_dir: dir
    } do
      assert [sandbox, root, opts] = one_call(:compile_inputs)
      assert sandbox == Path.join(dir, "_build/juggernaut/sandbox")
      assert root == dir
      assert opts == [deps_path: Path.join(dir, "deps")]
    end

    test "tells each event as it happens", %{run: run, events: events} do
      names = event_names(events)
      assert hd(names) == :run_started
      assert List.last(names) == :run_finished
      assert {:run_started, %Run{id: id}} = hd(events)
      assert id == run.id
      assert {:run_finished, ^run} = List.last(events)

      [{:plan, plan}] = for {:plan, _} = event <- events, do: event
      assert plan.mutants == length(run.mutants)
      assert plan.by_file == %{"lib/demo.ex" => length(run.mutants)}
      assert plan.ignored == 0

      assert [{:reuse, %{reused: 0, recorded_ms: 0}}] = for({:reuse, _} = e <- events, do: e)

      mutant_events = for {:mutant, mutant, result} <- events, do: {mutant.id, result.status}
      assert Enum.sort(mutant_events) == Enum.sort(Enum.map(run.mutants, &{&1.id, :killed}))

      started = for {:phase_started, name} <- events, do: name
      finished = for {:phase_finished, %Phase{name: name}} <- events, do: name
      assert started == phase_names(run)
      assert finished == phase_names(run)
      refute :warning in names
      refute :boot_lane in names
    end
  end

  defp run_config(dir) do
    {:ok, config} = Config.load(dir, %{})
    config
  end

  test "each mutant's outcome is a telemetry event; the run's stop carries the verdict", %{
    tmp_dir: dir
  } do
    config = project(dir)
    FakeHarness.script(verdict: fn _job -> :survived end)

    attach_telemetry([[:juggernaut, :mutant, :stop], [:juggernaut, :run, :stop]])
    {:ok, run} = Engine.run(request(dir, config))

    stops = telemetry([:juggernaut, :mutant, :stop], run.id)
    assert length(stops) == length(run.mutants)

    for {measurements, meta} <- stops do
      mutant = Enum.find(run.mutants, &(&1.id == meta.mutant_id))
      assert meta.operator == mutant.operator
      assert meta.status == :survived
      assert meta.kill_kind == nil
      assert meta.selection == :tests
      assert meta.worker == 1
      assert meta.reused? == false
      assert measurements.tests == 1
      assert measurements.duration == System.convert_time_unit(5, :millisecond, :native)
    end

    assert [{_measurements, meta}] = telemetry([:juggernaut, :run, :stop], run.id)
    assert meta.verdict == :fail
    assert meta.exit_code == 1
    assert meta.counts == run.summary.counts
    assert meta.lane == :gate
    assert meta.scope == :files
  end

  # HOL-183: the test file builds %Limit{}, so the struct's defaults are compiled into the
  # test; the workers trace that, and a change to lib/limit.ex brings the results down.
  describe "compile-time inputs (HOL-183)" do
    setup %{tmp_dir: dir} do
      config = project(dir)

      File.write!(
        Path.join(dir, "lib/limit.ex"),
        "defmodule Limit do\n  defstruct max: 10\nend\n"
      )

      git!(dir, ["add", "."])
      git!(dir, ["commit", "-q", "-m", "limit"])
      %{config: config}
    end

    test "a change to what a test file compiles in brings its results down", %{
      tmp_dir: dir,
      config: config
    } do
      FakeHarness.script(test_graph: %{"test/demo_test.exs" => %{"lib/limit.ex" => "export"}})
      {:ok, first} = Engine.run(request(dir, config))
      assert first.summary.cache_written.written

      FakeHarness.script()
      {:ok, same} = Engine.run(request(dir, config, %{verify?: false}))
      assert same.summary.counts.reused == length(first.mutants)

      File.write!(Path.join(dir, "lib/limit.ex"), "defmodule Limit do\n  defstruct max: 5\nend\n")
      git!(dir, ["commit", "-q", "-am", "limit 5"])
      FakeHarness.script()
      {:ok, changed} = Engine.run(request(dir, config))
      assert changed.summary.counts.reused == 0
      assert changed.summary.reused.miss.mutants == %{code: length(first.mutants)}
    end

    test "a file a test file reads while it compiles is an input, named from the root", %{
      tmp_dir: dir,
      config: config
    } do
      # The worker names it in the sandbox, where it loaded the test file; untracked, so
      # only the entries rest on it.
      File.mkdir_p!(Path.join(dir, "data"))
      File.write!(Path.join(dir, "data/cases.txt"), "1\n")
      resource = Path.join([Juggernaut.Sandbox.dir(dir), "data", "cases.txt"])
      externals = %{"test/demo_test.exs" => [resource]}
      FakeHarness.script(test_externals: externals)
      {:ok, first} = Engine.run(request(dir, config))
      assert first.summary.cache_written.written

      FakeHarness.script()
      {:ok, same} = Engine.run(request(dir, config, %{verify?: false}))
      assert same.summary.counts.reused == length(first.mutants)

      File.write!(Path.join(dir, "data/cases.txt"), "2\n")
      FakeHarness.script()
      {:ok, changed} = Engine.run(request(dir, config))
      assert changed.summary.counts.reused == 0
      assert changed.summary.reused.miss.mutants == %{code: length(first.mutants)}
    end

    test "workers that traced nothing leave nothing written, and say why", %{
      tmp_dir: dir,
      config: config
    } do
      FakeHarness.script(test_graph: nil)
      {:ok, run} = Engine.run(request(dir, config))

      assert run.summary.cache_written == %{
               written: false,
               entries: 0,
               reason:
                 "the compile-time inputs could not be read: the workers did not trace " <>
                   "their test files' compile-time dependencies"
             }
    end

    test "a run that cannot read them writes nothing, and says why", %{
      tmp_dir: dir,
      config: config
    } do
      FakeHarness.script(compile_inputs: fn _sandbox, _root, _opts -> {:error, "xref raised"} end)
      {:ok, run} = Engine.run(request(dir, config))

      assert run.summary.cache_written == %{
               written: false,
               entries: 0,
               reason: "the compile-time inputs could not be read: xref raised"
             }
    end
  end

  # The inner lane: a gate verifies each cached kill, so it boots a pool to run them.
  describe "a run the cache answers whole" do
    setup %{tmp_dir: dir} do
      config = project(dir)
      FakeHarness.script()
      {:ok, first} = Engine.run(request(dir, config))
      _ = events()
      FakeHarness.script()
      {:ok, second} = Engine.run(request(dir, config, %{lane: :inner}))
      %{first: first, second: second, events: events()}
    end

    test "boots no pool and reuses every result", %{first: first, second: second} do
      assert FakeHarness.call_names() == [:build]
      assert phase_names(second) == [:prepare, :plan, :mutate, :compile, :probe, :report]
      assert second.summary.verdict == :pass
      assert second.summary.reused.verify == nil
      assert second.summary.counts.reused == length(first.mutants)
      assert Enum.all?(Map.values(second.results), &(&1.reused_from == first.id))
      assert Enum.all?(Map.values(second.results), &(&1.status == :killed))
      assert second.workers == nil

      assert second.summary.cache_written == %{
               written: false,
               entries: 0,
               reason: "the inner lane only reads the cache"
             }

      assert second.summary.reused.miss == %{globals: nil, mutants: %{}, unkeyed: []}
    end

    test "tells its probe phase and the reuse, then each result", %{
      first: first,
      second: second,
      events: events
    } do
      assert {:phase_started, :probe} in events

      assert [%Phase{started_ms: started}] =
               for({:phase_finished, %Phase{name: :probe} = p} <- events, do: p)

      assert started >= 0

      recorded = first.results |> Map.values() |> Enum.map(& &1.duration_ms) |> Enum.sum()
      assert {:reuse, %{reused: length(first.mutants), recorded_ms: recorded}} in events
      mutant_events = for {:mutant, _mutant, result} <- events, do: result.reused_from
      assert mutant_events == List.duplicate(first.id, length(first.mutants))
      assert [_ | _] = for(%Phase{name: :probe} = p <- second.phases, do: p)
    end
  end

  # HOL-610's closure: a gate verdict never rests on a kill only the cache saw. Each cached
  # kill's mutant is measured again by its normal job, its cached killer struck first.
  describe "a gate run the cache answers" do
    setup %{tmp_dir: dir} do
      config = project(dir)
      FakeHarness.script()
      {:ok, first} = Engine.run(request(dir, config))
      _ = events()
      %{config: config, first: first}
    end

    defp again(dir, config, verdict, extra \\ %{}) do
      FakeHarness.script(verdict: verdict)
      {:ok, run} = Engine.run(request(dir, config, extra))
      run
    end

    defp main_jobs do
      for [jobs, _workers, _opts] <- calls(:run_jobs), job <- jobs, do: job
    end

    test "measures each cached kill again by its normal job; killed again, it is verified", %{
      tmp_dir: dir,
      config: config,
      first: first
    } do
      run = again(dir, config, fn _job -> :killed end)
      mutants = length(first.mutants)

      assert :start_pool in FakeHarness.call_names()
      # One dispatch, the main one: no job of its own verifies anything.
      assert [[jobs, _workers, opts]] = calls(:run_jobs)
      assert length(jobs) == mutants
      refute Enum.any?(jobs, &(&1.selection == :verify))
      assert opts[:control?] == true

      assert run.summary.verdict == :pass
      assert run.summary.counts.reused == 0
      # Fresh results of this build: none reused, each kill marked.
      assert Enum.all?(Map.values(run.results), &(&1.reused_from == nil and &1.verified))

      assert run.summary.reused.verify == %{
               verified: mutants,
               remeasured: mutants,
               failed: 0,
               errors: 0
             }

      # Written as any fresh result is, without the mark: a later run measured nothing.
      assert run.summary.cache_written.entries == mutants
      verified = for {:mutant, _mutant, result} <- events(), do: result.verified
      assert verified == List.duplicate(true, mutants)
    end

    # Review round 3 (G1, f2): with no job of its own, a verification cannot differ from
    # the fresh job: the held kill's job is the job of a run whose history names the same
    # killer.
    test "a held kill's job equals a fresh run's job, with the same killer first", %{
      tmp_dir: dir,
      config: config
    } do
      cached = again(dir, config, fn _job -> :killed end)
      cached_jobs = Enum.sort_by(main_jobs(), & &1.mutant.id)
      assert cached.summary.reused.verify.remeasured == length(cached_jobs)
      assert cached_jobs != []
      # With no cache, the history is the cached run's: its killers are the cached ones.
      _fresh = again(dir, config, fn _job -> :killed end, %{cache: false})
      fresh_jobs = Enum.sort_by(main_jobs(), & &1.mutant.id)

      assert cached_jobs == fresh_jobs
    end

    test "a cached kill its test no longer kills is its fresh result", %{
      tmp_dir: dir,
      config: config,
      first: first
    } do
      [stale | _] = first.mutants

      run =
        again(dir, config, fn
          %{mutant: %{id: id}} when id == stale.id -> :survived
          _job -> :killed
        end)

      assert %Result{status: :survived, reused_from: nil, verified: false} = run.results[stale.id]
      assert run.summary.verdict == :fail
      mutants = length(first.mutants)

      assert run.summary.reused.verify == %{
               verified: mutants - 1,
               remeasured: mutants,
               failed: 1,
               errors: 0
             }
    end

    test "a harness error is reported, never the kill it could not repeat", %{
      tmp_dir: dir,
      config: config,
      first: first
    } do
      [broken | _] = first.mutants

      run =
        again(dir, config, fn
          %{mutant: %{id: id}} when id == broken.id -> :harness_error
          _job -> :killed
        end)

      assert %Result{status: :harness_error, verified: false} = run.results[broken.id]
      assert run.summary.exit_code == 3
      assert run.summary.reused.verify.errors == 1
      assert run.summary.reused.verify.failed == 0
      assert {:ok, _path} = Juggernaut.Report.write(%{env: %{}, root: dir}, [])
    end

    test "a kill again carries this build's evidence", %{tmp_dir: dir, config: config} do
      run = again(dir, config, fn _job -> {:killed, :exception} end)
      assert Enum.all?(Map.values(run.results), &(&1.verified and &1.kill_kind == :exception))
      assert run.summary.kill_kinds.exception == length(run.mutants)
    end

    test "a cached kill left pending (the budget spent) counts as remeasured only", %{
      tmp_dir: dir,
      config: config,
      first: first
    } do
      run = again(dir, config, fn _job -> :pending end, %{budget_ms: 0})
      assert run.summary.verdict == :incomplete
      mutants = length(first.mutants)

      assert run.summary.reused.verify == %{
               verified: 0,
               remeasured: mutants,
               failed: 0,
               errors: 0
             }
    end

    test "tells one cache lookup, though it looked up before booting the pool too", %{
      tmp_dir: dir,
      config: config,
      first: first
    } do
      attach_telemetry([[:juggernaut, :cache, :lookup]])
      run = again(dir, config, fn _job -> :killed end)
      mutants = length(first.mutants)

      assert [{%{hits: ^mutants, misses: 0}, _meta}] =
               telemetry([:juggernaut, :cache, :lookup], run.id)
    end

    test "with verify? off, the gate takes the cached kills as they are (tests only)", %{
      tmp_dir: dir,
      config: config
    } do
      run = again(dir, config, fn _job -> :survived end, %{verify?: false})
      assert FakeHarness.call_names() == [:build]
      assert run.summary.verdict == :pass
      assert run.summary.reused.verify == nil
    end

    test "a release run reads no cache and verifies nothing", %{tmp_dir: dir, config: config} do
      run = again(dir, config, fn _job -> :killed end, %{lane: :release})
      assert run.summary.reused.verify == nil
      refute Enum.any?(Map.values(run.results), & &1.verified)
    end
  end

  test "HOL-610: a cached timeout kill is measured again too", %{tmp_dir: dir} do
    config = project(dir)
    FakeHarness.script()
    {:ok, first} = Engine.run(request(dir, config))
    # Make every cached kill a timeout kill.
    cache = Layout.cache_file(Store.root(dir))

    for path <- Path.wildcard(Path.join(cache, "**/*.json")) do
      File.write!(path, String.replace(File.read!(path), ~s("assertion"), ~s("timeout")))
    end

    FakeHarness.script()
    {:ok, run} = Engine.run(request(dir, config))
    mutants = length(first.mutants)
    assert length(for([jobs, _w, _o] <- calls(:run_jobs), job <- jobs, do: job)) == mutants

    assert run.summary.reused.verify == %{
             verified: mutants,
             remeasured: mutants,
             failed: 0,
             errors: 0
           }

    assert Enum.all?(Map.values(run.results), &(&1.reused_from == nil))
  end

  # HOL-610, the baseline (verify-baseline): a gate run's baseline is a --no-cache run's,
  # the tests of its reused survivors included, so a change the cache cannot see that fails
  # one of them stops the gate as it stops a run with no cache.
  describe "a gate run's baseline" do
    @surv_test {SurvTest, :"test s"}

    setup %{tmp_dir: dir} do
      config = project(dir)
      File.write!(Path.join(dir, "test/surv_test.exs"), "defmodule SurvTest do\nend\n")
      git!(dir, ["add", "."])
      git!(dir, ["commit", "-q", "-m", "surv"])
      %{config: config}
    end

    # Two test files: DemoTest kills the mutants of the first clause, SurvTest alone covers
    # the others, which survive.
    defp surv_script(overrides \\ %{}) do
      tests = %{
        FakeHarness.test_id() => %{file: "test/demo_test.exs", excluded?: false, tags: []},
        @surv_test => %{file: "test/surv_test.exs", excluded?: false, tags: []}
      }

      FakeHarness.script(
        Map.merge(
          %{
            tests: tests,
            hits: fn
              %{clause: 0} -> [{:test, FakeHarness.test_id()}]
              _mutant -> [{:test, @surv_test}]
            end,
            verdict: fn
              %{tests: [@surv_test | _]} -> :survived
              _job -> :killed
            end
          },
          Map.new(overrides)
        )
      )
    end

    defp baseline_tests do
      [[_workers, tests, _opts]] = calls(:baseline)
      Enum.sort(tests)
    end

    test "is a --no-cache run's, a reused survivor's own tests included", %{
      tmp_dir: dir,
      config: config
    } do
      surv_script()
      {:ok, first} = Engine.run(request(dir, config))
      statuses = first.results |> Map.values() |> Enum.map(& &1.status)
      assert :survived in statuses and :killed in statuses

      surv_script()
      {:ok, cached} = Engine.run(request(dir, config))
      assert cached.summary.counts.reused > 0
      assert Enum.all?(main_jobs(), &(&1.tests != [@surv_test]))
      cached_baseline = baseline_tests()

      surv_script()
      {:ok, _fresh} = Engine.run(request(dir, config, %{cache: false}))

      assert cached_baseline == baseline_tests()
      assert @surv_test in cached_baseline
    end

    test "runs when every result is a cached survivor, and its failure stops the gate", %{
      tmp_dir: dir,
      config: config
    } do
      surv_script(verdict: fn _job -> :survived end)
      {:ok, first} = Engine.run(request(dir, config))
      mutants = length(first.mutants)

      surv_script(verdict: fn _job -> :survived end)
      {:ok, cached} = Engine.run(request(dir, config))
      assert :start_pool in FakeHarness.call_names()
      assert main_jobs() == []
      assert cached.summary.counts.reused == mutants
      assert @surv_test in baseline_tests()

      failure = Error.infrastructure("baseline failed", %{category: "baseline"})
      surv_script(baseline: fn _w, _t, _o -> {:error, failure} end)
      assert {:error, %Error{message: "baseline failed"}} = Engine.run(request(dir, config))
    end
  end

  test "a changed test file boots the pool again", %{tmp_dir: dir} do
    config = project(dir)
    FakeHarness.script()
    {:ok, _first} = Engine.run(request(dir, config))
    File.write!(Path.join(dir, "test/demo_test.exs"), @test_file <> "\n# changed\n")
    git!(dir, ["commit", "-qam", "test"])
    FakeHarness.script()
    {:ok, second} = Engine.run(request(dir, config))
    assert :start_pool in FakeHarness.call_names()
    assert :pool_boot in phase_names(second)
  end

  test "a cache miss on a later run boots the pool and runs only the miss", %{tmp_dir: dir} do
    config = project(dir)
    FakeHarness.script()
    {:ok, first} = Engine.run(request(dir, config))
    [one | _] = first.mutants
    # The kept index and warm record still know the mutants; the cache entry is gone.
    cache = Path.join(Store.root(dir), "cache")
    File.rm_rf!(cache)
    FakeHarness.script()
    {:ok, second} = Engine.run(request(dir, config))
    assert :start_pool in FakeHarness.call_names()
    assert second.results[one.id].reused_from == nil
  end

  # HOL-587: a run over files of a thousand mutants each parsed every file a thousand times,
  # for minutes, between the pool's boot and the probe, in no phase.
  test "each file is read and hashed once, in the probe phase, however many mutants and tests it has",
       %{tmp_dir: dir} do
    config = project(dir)
    tests = for n <- 1..3, into: %{}, do: {{DemoTest, :"test #{n}"}, demo_test()}
    FakeHarness.script(%{tests: tests, hits: fn _mutant -> [{:test, {DemoTest, :"test 1"}}] end})

    {{:ok, run}, calls} =
      traced([{Telemetry, :span_phase, 3}, {Index, :file_hash, 2}, {Footprint, :file, 1}], fn ->
        Engine.run(request(dir, config, %{lane: :release}))
      end)

    assert length(run.mutants) > 5

    {_phase, hashed} =
      Enum.reduce(calls, {nil, []}, fn
        {Telemetry, :span_phase, [_run_id, phase, _fun]}, {_phase, acc} -> {phase, acc}
        {Index, :file_hash, [^dir, file]}, {phase, acc} -> {phase, [{phase, :read, file} | acc]}
        {Footprint, :file, [source]}, {phase, acc} -> {phase, [{phase, :parsed, source} | acc]}
      end)

    for once <- [{:read, "lib/demo.ex"}, {:parsed, @demo}, {:read, "test/demo_test.exs"}] do
      {what, file} = once
      assert for({phase, ^what, ^file} <- hashed, do: phase) == [:probe]
    end
  end

  defp demo_test, do: %{file: "test/demo_test.exs", excluded?: false, tags: []}

  # The result of `fun` and the calls this process made in it to `functions`, in order.
  defp traced(functions, fun) do
    me = self()
    collector = spawn_link(fn -> collect(me, []) end)
    session = :trace.session_create(:pipeline_test, collector, [])

    try do
      for mfa <- functions, do: 1 = :trace.function(session, mfa, true, [:local])
      1 = :trace.process(session, me, true, [:call])
      result = fun.()
      ref = :trace.delivered(session, me)
      assert_receive {:trace_delivered, ^me, ^ref}, 5_000
      send(collector, :done)
      assert_receive {:calls, calls}, 5_000
      {result, calls}
    after
      :trace.session_destroy(session)
    end
  end

  defp collect(parent, calls) do
    receive do
      {:trace, ^parent, :call, call} -> collect(parent, [call | calls])
      :done -> send(parent, {:calls, Enum.reverse(calls)})
    end
  end

  test "a mutant no test reaches is no_coverage, with no job", %{tmp_dir: dir} do
    config = project(dir)
    FakeHarness.script(hits: fn _mutant -> [] end)
    {:ok, run} = Engine.run(request(dir, config))

    assert statuses(run) == [:no_coverage]

    for result <- Map.values(run.results) do
      assert result.selection == :none
      assert is_binary(result.reason)
    end

    assert [[[], _workers, _opts]] = calls(:run_jobs)
    assert calls(:baseline) == []
    assert run.summary.verdict == :fail
  end

  test "a mutant that does not compile is compile_error and runs no job", %{tmp_dir: dir} do
    config = project(dir)

    FakeHarness.script(
      build: fn root, inputs, opts ->
        {:ok, build} = FakeHarness.default_build(root, inputs, opts)
        [bad | good] = build.mutants

        {:ok,
         %{
           build
           | mutants: good,
             excluded: [%{mutant: bad, status: :compile_error, reason: "undefined function"}]
         }}
      end
    )

    {:ok, run} = Engine.run(request(dir, config))
    [bad | _] = run.mutants

    assert %Result{status: :compile_error, reason: "undefined function"} = run.results[bad.id]
    [[jobs, _, _]] = calls(:run_jobs)
    refute bad.id in Enum.map(jobs, & &1.mutant.id)
    assert run.summary.counts.compile_error == 1
    # The run keeps every mutant, each with the switch the build gave it (nil when none).
    assert Enum.find(run.mutants, &(&1.id == bad.id)).switch == nil
    assert Enum.all?(tl(run.mutants), &is_integer(&1.switch))
  end

  test "a mutant the compile budget gave up on is unproven, not a compile error",
       %{tmp_dir: dir} do
    config = project(dir)
    reason = "poison isolation stopped after 32 compiles of the function's mutants"

    FakeHarness.script(
      build: fn root, inputs, opts ->
        {:ok, build} = FakeHarness.default_build(root, inputs, opts)
        [stopped | good] = build.mutants

        {:ok,
         %{
           build
           | mutants: good,
             excluded: [%{mutant: stopped, status: :unproven, reason: reason}]
         }}
      end
    )

    {:ok, run} = Engine.run(request(dir, config))
    [stopped | _] = run.mutants

    assert %Result{status: :unproven, reason: ^reason, origin: :build} =
             run.results[stopped.id]

    [[jobs, _, _]] = calls(:run_jobs)
    refute stopped.id in Enum.map(jobs, & &1.mutant.id)
    assert run.summary.counts.unproven == 1 and run.summary.counts.compile_error == 0
  end

  test "a run whose every mutant is ignored compiles nothing and boots no pool", %{
    tmp_dir: dir
  } do
    config = project(dir)

    File.write!(
      Path.join(dir, "lib/demo.ex"),
      String.replace(
        @demo,
        "  def sign",
        "  # juggernaut:ignore nothing to test here\n  def sign"
      )
    )

    git!(dir, ["commit", "-qam", "ignore"])
    FakeHarness.script()
    {:ok, run} = Engine.run(request(dir, config))

    assert statuses(run) == [:ignored]
    assert FakeHarness.calls() == []
    assert phase_names(run) == [:prepare, :plan, :mutate, :report]

    for result <- Map.values(run.results),
        do: assert(result.reason == "nothing to test here")

    assert [{:plan, %{ignored: n, mutants: n}}] = for({:plan, _} = e <- events(), do: e)
    assert n == length(run.mutants)
  end

  test "an empty plan records a run with no mutants", %{tmp_dir: dir} do
    config = project(dir)
    FakeHarness.script()

    {:ok, run} =
      Engine.run(request(dir, config, %{inventory_filter: &{:ok, %{&1 | mutants: []}}}))

    assert run.mutants == []
    assert run.results == %{}
    assert FakeHarness.calls() == []
    assert run.summary.cache_written.written == false
  end

  test "an error from the plan stops the run before anything is recorded", %{tmp_dir: dir} do
    config = project(dir)
    FakeHarness.script()

    File.write!(
      Path.join(dir, "lib/demo.ex"),
      String.replace(@demo, "  def sign(_n)", "  # juggernaut:ignore\n  def sign(_n)")
    )

    assert {:error,
            %Error{type: :usage, message: "invalid ignore comments:\n  lib/demo.ex:3: " <> _} =
              error} =
             Engine.run(request(dir, config))

    assert [%{file: "lib/demo.ex", line: 3, code: code}] = error.details.issues
    assert is_binary(code)
    assert FakeHarness.calls() == []

    assert {:error, _none} = Runs.load_scored(Store.root(dir))
  end

  test "an ignore warning stops the run only under strict_ignores", %{tmp_dir: dir} do
    config = project(dir)

    warned =
      String.replace(
        @demo,
        "  def sign(_n)",
        "  # juggernaut:ignore[no_such_family] why\n  def sign(_n)"
      )

    File.write!(Path.join(dir, "lib/demo.ex"), warned)
    FakeHarness.script()

    assert {:ok, _run} = Engine.run(request(dir, config))

    assert {:error,
            %Error{type: :usage, message: "invalid ignore comments:\n  lib/demo.ex:3: " <> _}} =
             Engine.run(request(dir, config, %{strict_ignores: true}))

    strict = %{config | strict_ignores: true}
    assert {:error, %Error{type: :usage}} = Engine.run(request(dir, strict))
  end

  defp changed_scope, do: %{kind: :changed, ref: "main", files: []}

  # A commit on a `work` branch that changes only `path`.
  defp widen!(dir, path) do
    git!(dir, ["checkout", "-q", "-b", "work"])
    File.write!(Path.join(dir, path), File.read!(Path.join(dir, path)) <> "\n# changed\n")
    git!(dir, ["commit", "-qam", "change #{path}"])
  end

  # HOL-212: what widened the changed scope (or could not) is kept in the run's scope, so
  # its documents say why core files appear, or why a run with no core tested nothing.
  test "the run's scope keeps what widened it, and a scope that could not be widened",
       %{tmp_dir: dir} do
    config = project(dir)
    widen!(dir, "mix.lock")
    FakeHarness.script()

    assert {:ok, run} = Engine.run(request(dir, config, %{scope: changed_scope()}))
    assert run.scope.widened == %{by: ["mix.lock"], core: true}
    # Told once, before the inventory, not again with the inventory's warnings.
    assert [%{code: :widened_to_core}] = for({:warning, warning} <- events(), do: warning)
    assert {:ok, stored} = Runs.load(Store.root(dir), run.id)
    assert stored.scope.widened == run.scope.widened

    assert {:ok, run} = Engine.run(request(dir, %{config | core: []}, %{scope: changed_scope()}))
    assert run.scope.widened == %{by: ["mix.lock"], core: false}
    assert run.summary.verdict == :pass
    assert {:ok, stored} = Runs.load(Store.root(dir), run.id)
    assert stored.scope.widened == run.scope.widened
  end

  test "a run whose changed scope nothing widened keeps no widening", %{tmp_dir: dir} do
    config = project(dir)
    widen!(dir, "lib/demo.ex")
    FakeHarness.script()

    assert {:ok, run} = Engine.run(request(dir, config, %{scope: changed_scope()}))
    refute Map.has_key?(run.scope, :widened)
  end

  # HOL-185: a core file that scored no mutant is named, so its core score is not read as
  # proof; it fails the run only under --fail-on-empty.
  test "names the core files that scored no mutant", %{tmp_dir: dir} do
    config = %{project(dir) | core: [Demo, "lib/shape.ex"]}
    File.write!(Path.join(dir, "lib/shape.ex"), "defmodule Shape do\n  defstruct [:x]\nend\n")
    FakeHarness.script()

    scope = %{kind: :files, ref: nil, files: ["lib/demo.ex", "lib/shape.ex"]}
    assert {:ok, run} = Engine.run(request(dir, config, %{scope: scope}))
    assert run.summary.verdict == :pass
    # The run.s scope keeps them, so every document names them (HOL-185, review F2).
    assert run.scope.unscored_core == ["lib/shape.ex"]

    assert [%{code: :unscored_core, message: message, file: nil, line: nil}] =
             for({:warning, w} <- events(), do: w)

    assert message ==
             "the core file lib/shape.ex scored no mutant: it holds no code Juggernaut " <>
               "mutates, or every mutant in it was ignored, equivalent, not compiled or " <>
               "unproven, so no test of it was measured"

    File.write!(Path.join(dir, "lib/point.ex"), "defmodule Point do
  defstruct [:x]
end
")
    config = %{config | core: [Demo, "lib/shape.ex", "lib/point.ex"]}
    scope = %{scope | files: ["lib/demo.ex", "lib/shape.ex", "lib/point.ex"]}
    assert {:ok, run} = Engine.run(request(dir, config, %{scope: scope}))
    assert [%{message: plural}] = for({:warning, w} <- events(), do: w)
    assert run.scope.unscored_core == ["lib/point.ex", "lib/shape.ex"]

    assert plural ==
             "the core files lib/point.ex, lib/shape.ex scored no mutant: they hold no " <>
               "code Juggernaut mutates, or every mutant in them was ignored, equivalent, " <>
               "not compiled or unproven, so no test of them was measured"
  end

  test "names a core file whose every mutant was ignored", %{tmp_dir: dir} do
    config = project(dir)
    ignored = "# juggernaut:ignore-file generated\n" <> @demo
    File.write!(Path.join(dir, "lib/demo.ex"), ignored)
    FakeHarness.script()

    assert {:ok, run} = Engine.run(request(dir, config))
    assert run.summary.counts.ignored > 0
    assert run.scope.unscored_core == ["lib/demo.ex"]

    assert [%{code: :unscored_core, message: "the core file lib/demo.ex scored no mutant" <> _}] =
             for({:warning, w} <- events(), do: w)
  end

  # HOL-185: --fail-on-empty fails what measured nothing: an unscored core file, a run
  # that scored no mutant, a changed scope whose base is HEAD.
  describe "fail_on_empty" do
    test "fails on a core file that scored no mutant, and names it", %{tmp_dir: dir} do
      config = %{project(dir) | core: [Demo, "lib/shape.ex"]}
      File.write!(Path.join(dir, "lib/shape.ex"), "defmodule Shape do\n  defstruct [:x]\nend\n")
      FakeHarness.script()

      scope = %{kind: :files, ref: nil, files: ["lib/demo.ex", "lib/shape.ex"]}
      assert {:ok, run} = Engine.run(request(dir, config, %{scope: scope, fail_on_empty: true}))

      assert run.summary.verdict == :fail and run.summary.exit_code == 1

      assert run.summary.failures == [
               %{rule: :empty, file: "lib/shape.ex", mutant_id: nil, score: nil, threshold: nil}
             ]
    end

    test "fails a changed scope whose base is HEAD, which scored nothing", %{tmp_dir: dir} do
      config = project(dir)
      FakeHarness.script()
      scope = %{kind: :changed, ref: "main", files: []}

      assert {:ok, run} = Engine.run(request(dir, config, %{scope: scope}))
      assert run.summary.verdict == :pass

      assert {:ok, run} = Engine.run(request(dir, config, %{scope: scope, fail_on_empty: true}))
      assert run.summary.verdict == :fail
      assert Enum.map(run.summary.failures, & &1.rule) == [:base, :empty]

      # --since with no ref measures against `base`, main here.
      since = %{kind: :since, ref: nil, files: []}
      assert {:ok, run} = Engine.run(request(dir, config, %{scope: since, fail_on_empty: true}))
      assert Enum.map(run.summary.failures, & &1.rule) == [:base, :empty]
    end

    # The base is HEAD, but the scope compared HEAD with the working tree and measured the
    # uncommitted work: that is not `base`.
    test "passes uncommitted work on the base branch, which scored", %{tmp_dir: dir} do
      config = project(dir)
      File.write!(Path.join(dir, "lib/demo.ex"), String.replace(@demo, ":other", ":negative"))
      FakeHarness.script()

      for scope <- [
            %{kind: :changed, ref: "main", files: []},
            %{kind: :since, ref: "HEAD", files: []}
          ] do
        assert {:ok, run} = Engine.run(request(dir, config, %{scope: scope, fail_on_empty: true}))
        assert run.summary.counts.killed > 0
        assert run.summary.failures == [], inspect(scope)
        assert run.summary.verdict == :pass and run.summary.exit_code == 0
      end
    end

    test "an untracked file on the base branch is not a base at HEAD", %{tmp_dir: dir} do
      config = project(dir)
      File.write!(Path.join(dir, "lib/new.ex"), "defmodule New do\n  defstruct [:x]\nend\n")
      FakeHarness.script()

      for scope <- [
            %{kind: :changed, ref: "main", files: []},
            %{kind: :since, ref: "HEAD", files: []}
          ] do
        assert {:ok, run} = Engine.run(request(dir, config, %{scope: scope, fail_on_empty: true}))
        assert Enum.map(run.summary.failures, & &1.rule) == [:empty], inspect(scope)
      end
    end

    test "does not take a git that cannot name HEAD for a base at HEAD", %{tmp_dir: dir} do
      config = project(dir)
      FakeHarness.script()

      git = fn
        ["rev-parse", "HEAD"], _root -> {:error, "no HEAD"}
        args, root -> Git.run(args, root)
      end

      scope = %{kind: :changed, ref: "main", files: []}
      extra = %{scope: scope, fail_on_empty: true, plan_opts: [git: git]}
      assert {:ok, run} = Engine.run(request(dir, config, extra))
      assert Enum.map(run.summary.failures, & &1.rule) == [:empty]
    end

    test "passes a changed scope whose base is not HEAD and which scored", %{tmp_dir: dir} do
      config = project(dir)
      git!(dir, ["checkout", "-q", "-b", "work"])
      File.write!(Path.join(dir, "lib/demo.ex"), String.replace(@demo, ":other", ":negative"))
      git!(dir, ["commit", "-qam", "change"])
      FakeHarness.script()

      scope = %{kind: :since, ref: "main", files: []}
      assert {:ok, run} = Engine.run(request(dir, config, %{scope: scope, fail_on_empty: true}))
      refute Enum.any?(run.summary.failures, &(&1.rule in [:base, :empty]))
      refute Map.has_key?(run.scope, :unscored_core)
    end
  end

  # HOL-597: an agent can add an ignore comment, and the score rises.
  describe "ignore comments that are new" do
    @ignored String.replace(
               @demo,
               "  def sign(_n)",
               "  # juggernaut:ignore[atom] never read\n  def sign(_n)"
             )
    @entry %{
      "file" => "lib/demo.ex",
      "line" => 3,
      "prefix" => "juggernaut:ignore",
      "filter" => ["atom"],
      "reason" => "never read"
    }

    defp head(dir), do: dir |> git!(["rev-parse", "--short=7", "HEAD"]) |> String.trim()

    defp new_ignores(dir, config, extra) do
      assert {:ok, run} = Engine.run(request(dir, config, extra))
      {run.summary.new_ignores, run.summary.new_ignores_since, run.id}
    end

    test "are those since the base, committed or not, also in clauses that did not change",
         %{tmp_dir: dir} do
      config = project(dir)
      base = head(dir)
      git!(dir, ["checkout", "-q", "-b", "work"])
      FakeHarness.script()
      since = %{"commit" => base, "basis" => "base", "run_id" => nil}
      changed = %{scope: %{kind: :changed, ref: "main", files: []}}

      # An edit that adds no comment: it looked, and found none.
      File.write!(Path.join(dir, "lib/demo.ex"), String.replace(@demo, ":other", ":negative"))
      assert {[], ^since, _id} = new_ignores(dir, config, changed)

      File.write!(Path.join(dir, "lib/demo.ex"), @ignored)
      assert {[@entry], ^since, _id} = new_ignores(dir, config, changed)
      git!(dir, ["commit", "-qam", "ignore"])
      assert {[@entry], ^since, _id} = new_ignores(dir, config, changed)

      # No clause changed here, so `--since` makes no mutant of this file.
      File.write!(
        Path.join(dir, "lib/demo.ex"),
        "# juggernaut:ignore-file generated\n" <> @demo
      )

      # With no ref, the configured base.
      extra = %{scope: %{kind: :since, ref: nil, files: []}}

      assert {[%{"line" => 1, "filter" => nil, "reason" => "generated"}], ^since, _id} =
               new_ignores(dir, config, extra)
    end

    test "follow a renamed file, and every comment of an untracked one is new", %{tmp_dir: dir} do
      config = project(dir)
      File.write!(Path.join(dir, "lib/demo.ex"), @ignored)
      git!(dir, ["commit", "-qam", "ignore"])
      git!(dir, ["checkout", "-q", "-b", "work"])
      git!(dir, ["mv", "lib/demo.ex", "lib/renamed.ex"])
      FakeHarness.script()
      changed = %{scope: %{kind: :changed, ref: "main", files: []}}
      assert {[], %{"basis" => "base"}, _id} = new_ignores(dir, config, changed)

      fresh = String.replace(@ignored, "Demo", "Fresh")
      File.write!(Path.join(dir, "lib/fresh.ex"), fresh)
      assert {[%{"file" => "lib/fresh.ex"}], %{}, _id} = new_ignores(dir, config, changed)
    end

    test "are those since the last comparable run when the run has no base", %{tmp_dir: dir} do
      config = project(dir)
      FakeHarness.script()
      full = %{scope: %{kind: :full, ref: nil, files: []}, argv: ["--full"]}

      # Nothing to compare with: not the same as none.
      assert {[], nil, first} = new_ignores(dir, config, full)
      commit = head(dir)

      File.write!(Path.join(dir, "lib/demo.ex"), @ignored)
      git!(dir, ["commit", "-qam", "ignore"])
      since = %{"commit" => commit, "basis" => "run", "run_id" => first}
      assert {[@entry], ^since, second} = new_ignores(dir, config, full)

      # Told once: the next run compares with the run that told it.
      since = %{"commit" => head(dir), "basis" => "run", "run_id" => second}
      assert {[], ^since, _id} = new_ignores(dir, config, full)
    end

    test "are not known when git cannot read what to compare with", %{tmp_dir: dir} do
      config = project(dir)
      FakeHarness.script()
      full = %{scope: %{kind: :full, ref: nil, files: []}}
      assert {[], nil, _id} = new_ignores(dir, config, full)

      # As in a shallow clone, or after a rebase and a clean-up.
      File.rm_rf!(Path.join(dir, ".git"))
      git!(dir, ["init", "-q", "-b", "main"])
      File.write!(Path.join(dir, "lib/demo.ex"), @ignored)
      git!(dir, ["add", "."])
      git!(dir, ["commit", "-q", "-m", "again"])
      assert {[], nil, _id} = new_ignores(dir, config, full)
    end

    test "count as new against a version that is not valid UTF-8, which has none",
         %{tmp_dir: dir} do
      config = project(dir)
      # A Latin-1 byte in a comment of the base, which this change re-encodes.
      latin1 = String.replace(@ignored, "defmodule", <<"# caf", 0xE9, "\ndefmodule">>)
      File.write!(Path.join(dir, "lib/demo.ex"), latin1)
      git!(dir, ["commit", "-qam", "latin-1"])
      git!(dir, ["checkout", "-q", "-b", "work"])

      File.write!(
        Path.join(dir, "lib/demo.ex"),
        String.replace(@ignored, "defmodule", "# café\ndefmodule")
      )

      FakeHarness.script()

      changed = %{scope: %{kind: :changed, ref: "main", files: []}}

      assert {[%{"line" => 4, "reason" => "never read"}], %{"basis" => "base"}, _id} =
               new_ignores(dir, config, changed)
    end

    test "are not compared, with a warning, when the comparison fails", %{tmp_dir: dir} do
      config = project(dir)
      FakeHarness.script()
      full = %{scope: %{kind: :full, ref: nil, files: []}, argv: ["--full"]}
      assert {[], nil, _first} = new_ignores(dir, config, full)
      File.write!(Path.join(dir, "lib/demo.ex"), @ignored)
      git!(dir, ["commit", "-qam", "ignore"])

      for {failure, why} <- [
            {:error, "cannot read lib/demo.ex"},
            # Git ends a sentence with a full stop; the warning goes on after it.
            {:error, "fatal: invalid object name 'nosuchref'."},
            {:raise, "boom"}
          ] do
        git = fn
          ["-c", "core.safecrlf=false", "cat-file" | _args], _root when failure == :raise ->
            raise why

          ["-c", "core.safecrlf=false", "cat-file" | _args], _root ->
            {:error, why}

          args, root ->
            Git.run(args, root)
        end

        # Touched since the run compared with, whichever it is, so git is asked for it.
        File.write!(Path.join(dir, "lib/demo.ex"), @ignored <> "# #{failure}\n")
        _old = events()
        extra = Map.put(full, :plan_opts, git: git)
        assert {[], nil, _id} = new_ignores(dir, config, extra)

        assert [%{message: message}] =
                 for({:warning, %{code: :new_ignores_not_compared} = w} <- events(), do: w)

        assert message =~ "new ignore comments were not compared with "
        assert message =~ String.trim_trailing(why, ".") <> ", so the reports say"
      end
    end

    test "are in the record of a run that ended with an error", %{tmp_dir: dir} do
      config = project(dir)
      File.write!(Path.join(dir, "lib/demo.ex"), @ignored)
      failure = Error.infrastructure("pool down", %{category: "pool", retry: true})
      FakeHarness.script(baseline: fn _workers, _tests, _opts -> {:error, failure} end)

      extra = %{scope: %{kind: :changed, ref: "main", files: []}}
      assert {:error, %Error{details: %{run_id: id}}} = Engine.run(request(dir, config, extra))
      assert {:ok, run} = Runs.load(Store.root(dir), {:id, id})
      assert run.summary.new_ignores == [@entry]
    end

    test "every report names them", %{tmp_dir: dir} do
      config = project(dir)
      File.write!(Path.join(dir, "lib/demo.ex"), @ignored)
      FakeHarness.script()
      scope = %{kind: :changed, ref: "main", files: []}
      assert {:ok, run} = Engine.run(request(dir, config, %{scope: scope}))
      render = fn view -> IO.iodata_to_binary(view.render(run, [])) end

      for view <- [View.Human, View.Markdown, View.Github, View.Agent, View.MTE] do
        output = render.(view)
        assert output =~ "lib/demo.ex" and output =~ "never read", inspect(view)
        assert output =~ head(dir), inspect(view)
      end

      assert %{"summary" => %{"new_ignores" => [@entry]}} = Jason.decode!(render.(View.Agent))
      assert %{"juggernaut" => %{"new_ignores" => [@entry]}} = Jason.decode!(render.(View.MTE))
    end
  end

  # HOL-217: the deprecation of mutare:ignore is told, not an ignore warning.
  test "strict_ignores does not stop a run on a mutare:ignore comment, which is told",
       %{tmp_dir: dir} do
    config = %{project(dir) | strict_ignores: true}
    ignored = String.replace(@demo, "  def sign(_n)", "  # mutare:ignore\n  def sign(_n)")
    File.write!(Path.join(dir, "lib/demo.ex"), ignored)
    FakeHarness.script()

    assert {:ok, _run} = Engine.run(request(dir, config))

    assert [{:warning, %{code: :deprecated_ignore_prefix, message: message}}] =
             for({:warning, _} = e <- events(), do: e)

    assert message =~ "1 mutare:ignore comment was honoured (lib/demo.ex:3)"
  end

  # HOL-176: under `unmatched_core: :warn` a core pattern that names nothing is told, not
  # an ignore warning, and so is an exclude glob that excludes nothing (HOL-186).
  test "strict_ignores does not stop a run on a core pattern or exclude glob that names nothing",
       %{tmp_dir: dir} do
    config = %{
      project(dir)
      | core: [Demo.Nope],
        unmatched_core: :warn,
        exclude: ["lib/gone.ex"],
        strict_ignores: true
    }

    FakeHarness.script()

    assert {:ok, run} = Engine.run(request(dir, config))
    assert run.scope.unmatched_core == ["Demo.Nope"]

    assert [:unmatched_core, :unused_exclude] =
             for({:warning, %{code: code}} <- events(), do: code)
  end

  # HOL-601: such a claim was in no report, as if it still applied.
  describe "a triage claim whose key no mutant has" do
    defp claims!(dir, keys) do
      entries =
        for key <- keys do
          %{"key" => key, "id" => "id-of-#{key}", "file" => "lib/demo.ex", "reason" => "same"}
          |> Map.put("function_hash", "h")
        end

      Triage.write(dir, %Triage{entries: entries})
    end

    defp claim_warnings,
      do: for({:warning, %{code: :unmatched_claim} = warning} <- events(), do: warning)

    @full %{kind: :full, ref: nil}

    test "is warned of, and named, by a run of the whole code base", %{tmp_dir: dir} do
      config = project(dir)
      FakeHarness.script()
      {:ok, run} = Engine.run(request(dir, config, %{scope: @full}))
      assert claim_warnings() == []

      claims!(dir, ["gone", hd(run.mutants).key])
      assert {:ok, _run} = Engine.run(request(dir, config, %{scope: @full}))

      assert [%{file: ".juggernaut.triage.json", line: nil, message: message}] = claim_warnings()

      assert message ==
               "1 triage claim names a mutant that no longer exists, or the config leaves it " <>
                 "out (id-of-gone): claim the mutant again if it has a new id, and remove a " <>
                 "claim that is of no more use with " <>
                 "mix juggernaut.triage --revoke ID"

      claims!(dir, for(n <- 1..7, do: "gone#{n}"))
      assert {:ok, _run} = Engine.run(request(dir, config, %{scope: @full}))
      assert [%{message: many}] = claim_warnings()

      assert many =~
               "7 triage claims name mutants that no longer exist, or the config leaves them " <>
                 "out (id-of-gone1, id-of-gone2, id-of-gone3, id-of-gone4, id-of-gone5 and 2 more): "
    end

    test "is not looked for in a run that plans less, nor on an ignored mutant",
         %{tmp_dir: dir} do
      config = project(dir)
      FakeHarness.script()
      claims!(dir, ["gone"])
      assert {:ok, _run} = Engine.run(request(dir, config))
      assert {:ok, _run} = Engine.run(request(dir, config, %{scope: @full, lane: :inner}))
      assert claim_warnings() == []

      ignored = "# juggernaut:ignore-file generated\n" <> @demo
      File.write!(Path.join(dir, "lib/demo.ex"), ignored)
      assert {:ok, run} = Engine.run(request(dir, config, %{scope: @full}))
      _ = claim_warnings()
      claims!(dir, [hd(run.mutants).key])
      assert {:ok, _run} = Engine.run(request(dir, config, %{scope: @full}))
      assert claim_warnings() == []
    end
  end

  # HOL-186: by default such a pattern stops the run before anything runs, exit 2.
  test "a core pattern that names nothing is a config error before the pool boots",
       %{tmp_dir: dir} do
    config = %{project(dir) | core: [Demo.Nope]}
    FakeHarness.script()

    assert {:error, %Error{type: :config, details: %{patterns: ["Demo.Nope"]}}} =
             Engine.run(request(dir, config))

    assert FakeHarness.calls() == []
  end

  test "an infrastructure error mid-run is recorded, as far as the run got", %{tmp_dir: dir} do
    config = project(dir)
    failure = Error.infrastructure("pool down", %{category: "pool", retry: true})
    FakeHarness.script(baseline: fn _workers, _tests, _opts -> {:error, failure} end)

    attach_telemetry([[:juggernaut, :run, :stop]])
    assert {:error, %Error{} = error} = Engine.run(request(dir, config))

    assert error.message == "pool down"
    assert error.category == "pool"
    assert error.retry == true
    assert %{run_id: run_id} = error.details
    assert {:ok, run} = Runs.load(Store.root(dir), run_id)
    assert run.summary.verdict == :error
    assert run.summary.exit_code == 3
    assert run.summary.error == "pool down"

    assert run.summary.cache_written == %{
             written: false,
             entries: 0,
             reason: "the run ended with an error"
           }

    assert phase_names(run) == [:prepare, :plan, :mutate, :compile, :pool_boot, :probe]
    assert run.recycles == []
    assert run.mutants != []
    assert %DateTime{} = run.finished_at
    assert :stop_pool in FakeHarness.call_names()
    assert [{_m, meta}] = telemetry([:juggernaut, :run, :stop], run_id)
    assert meta.verdict == :error
    assert meta.exit_code == 3
    assert meta.counts == %{}
  end

  test "an infrastructure error in a run that records nothing is returned as it is", %{
    tmp_dir: dir
  } do
    config = project(dir)
    failure = Error.infrastructure("no boot", %{category: "pool", retry: false})
    FakeHarness.script(await: fn _pool -> {:error, failure} end)

    assert {:error, ^failure} = Engine.run(request(dir, config, %{record?: false}))
    assert {:error, _none} = Runs.load_scored(Store.root(dir))
  end

  test "a usage error is never recorded as a run", %{tmp_dir: dir} do
    config = project(dir)
    usage = Error.usage("no such thing")
    FakeHarness.script()

    assert {:error, ^usage} =
             Engine.run(request(dir, config, %{inventory_filter: fn _ -> {:error, usage} end}))

    assert {:error, _none} = Runs.load_scored(Store.root(dir))
  end

  test "record?: false writes no run, no history and no cache", %{tmp_dir: dir} do
    config = project(dir)
    FakeHarness.script()
    {:ok, run} = Engine.run(request(dir, config, %{record?: false}))

    assert run.summary.verdict == :pass
    assert run.summary.cache_written == nil
    refute :cache in phase_names(run)
    assert {:error, _none} = Runs.load_scored(Store.root(dir))
    assert History.read(Store.root(dir)).records == []
  end

  describe "the checkout lock" do
    test "a lock another run holds stops the run with exit 3", %{tmp_dir: dir} do
      config = project(dir)
      store = Store.root(dir)
      {:ok, _} = Layout.ensure(store)
      # A live holder: this host and this OS pid, which is running. An unreadable lock would
      # do only while it is younger than 2 s, which a loaded host can outlast.
      {:ok, _} = Lock.acquire(store, "other-run")
      held = File.read!(Layout.lock_file(store))
      FakeHarness.script()

      assert {:error, %Error{category: "lock", message: message, details: details}} =
               Engine.run(request(dir, config))

      assert message =~ "checkout lock held by OS pid #{System.pid()}"
      assert details.holder["run_id"] == "other-run"
      assert FakeHarness.calls() == []
      assert File.read!(Layout.lock_file(store)) == held
    end

    test "--force-unlock takes it over and says so once the run has started", %{tmp_dir: dir} do
      config = project(dir)
      store = Store.root(dir)
      {:ok, _} = Layout.ensure(store)
      File.write!(Layout.lock_file(store), "not a lock")
      FakeHarness.script()

      assert {:ok, _run} = Engine.run(request(dir, config, %{force_unlock: true}))

      assert [{:warning, warning}] = for({:warning, _} = e <- events(), do: e)

      assert warning == %{
               code: :lock_takeover,
               message: "removed an unreadable checkout lock, as --force-unlock asked",
               file: nil,
               line: nil
             }

      refute File.exists?(Layout.lock_file(store))
    end

    # HOL-320: a store moved aside with its coverage index loses the index; never silently.
    test "a store moved aside with its coverage index is warned of, and named in the scope",
         %{tmp_dir: dir} do
      config = project(dir)
      store = Store.root(dir)
      File.mkdir_p!(Path.join(store, "coverage"))
      File.write!(Layout.coverage_index_file(store), "not an index")
      FakeHarness.script()

      assert {:ok, run} = Engine.run(request(dir, config))
      [old] = Path.wildcard(store <> "-old-*")
      index = Layout.coverage_index_file(old)
      assert File.read!(index) == "not an index"
      assert run.scope.index_moved_aside == index

      assert [{:warning, %{code: :index_moved_aside, message: message, file: nil, line: nil}}] =
               for({:warning, _} = e <- events(), do: e)

      assert message == View.index_moved_aside_line(index)
      assert {:ok, %{scope: %{index_moved_aside: ^index}}} = Runs.load(store, {:latest, 0})

      # A store moved aside without an index loses none: no warning.
      File.rm_rf!(Path.join(store, "coverage"))
      File.write!(Layout.layout_file(store), "0\n")
      FakeHarness.script()
      assert {:ok, run} = Engine.run(request(dir, config))
      refute Map.has_key?(run.scope, :index_moved_aside)
      assert for({:warning, _} = e <- events(), do: e) == []
      assert length(Path.wildcard(store <> "-old-*")) == 2
    end

    test "a server's run tells the index the server moved aside as it started",
         %{tmp_dir: dir} do
      config = project(dir)
      store = Store.root(dir)
      {:ok, _layout} = Layout.ensure(store)
      {:ok, lock} = Lock.acquire(store, "server-1")
      FakeHarness.script()
      index = "/p/_build/juggernaut-old-20261207T080000Z/coverage/index.etf"

      me = self()
      told = fn -> send(me, {:event, :told}) end
      server_run = %{lock?: false, index_moved_aside: index, index_told: told}

      # A config error before the pipeline starts tells nothing (HOL-320 review).
      File.write!(WarmSafe.path(dir), ~s({"format": 99, "entries": []}))
      assert {:error, %Error{type: :config}} = Engine.run(request(dir, config, server_run))
      assert events() == []
      File.rm!(WarmSafe.path(dir))

      assert {:ok, run} = Engine.run(request(dir, config, server_run))
      assert run.scope.index_moved_aside == index

      # Told once the warning is out, so the server hands the index to no later run.
      assert [{:warning, %{code: :index_moved_aside}}, :told] =
               for(event <- events(), match?({:warning, _}, event) or event == :told, do: event)

      Lock.release(lock)
    end

    test "a store holding only a coverage index that reads is adopted, not moved aside",
         %{tmp_dir: dir} do
      config = project(dir)
      store = Store.root(dir)
      File.mkdir_p!(Path.join(store, "coverage"))
      :ok = Index.write(Layout.coverage_index_file(store), %Index{globals: "g"})
      FakeHarness.script()

      assert {:ok, run} = Engine.run(request(dir, config))
      assert Path.wildcard(store <> "-old-*") == []
      assert File.read!(Layout.layout_file(store)) == "1\n"
      refute Map.has_key?(run.scope, :index_moved_aside)
      assert for({:warning, _} = e <- events(), do: e) == []
    end

    test "a core pattern that names nothing is warned of in every run, and in its scope",
         %{tmp_dir: dir} do
      config = project(dir, ~S|[core: [Demo, "lib/biling/**"], unmatched_core: :warn]|)
      FakeHarness.script()

      assert {:ok, run} = Engine.run(request(dir, config))

      assert [{:warning, %{code: :unmatched_core, message: message}}] =
               for({:warning, _} = e <- events(), do: e)

      assert message =~ ~S|the core pattern "lib/biling/**" names no source file|
      assert run.scope.unmatched_core == ["lib/biling/**"]
    end

    # HOL-299: a changed test the index does not know is followed by name, which the run
    # says, even under strict_ignores (it is no ignore warning).
    test "a changed test followed by name is warned of, and in the run's scope",
         %{tmp_dir: dir} do
      config = project(dir, "[core: [Demo], strict_ignores: true]")
      git!(dir, ["checkout", "-q", "-b", "work"])
      File.write!(Path.join(dir, "test/demo_test.exs"), @test_file <> "\n# weakened\n")
      git!(dir, ["commit", "-qam", "weaken"])
      FakeHarness.script()

      scope = %{kind: :changed, ref: "main", files: []}
      extra = %{scope: scope, plan_opts: [index: nil]}
      assert {:ok, run} = Engine.run(request(dir, config, extra))

      assert [{:warning, %{code: :test_followed_by_name, file: "test/demo_test.exs"} = w}] =
               for({:warning, _} = e <- events(), do: e)

      assert w.message =~ "followed by name: lib/demo.ex, whole"

      assert run.scope.followed_by_name == [
               %{test: "test/demo_test.exs", sources: ["lib/demo.ex"]}
             ]

      assert run.mutants != []
    end

    # HOL-461: each run writes the index, so a run of any scope must leave in it all the
    # test was ever seen to cover.
    test "the index keeps what a changed test covered, whatever runs", %{tmp_dir: dir} do
      config = project(dir)
      test = "test/demo_test.exs"
      covered = %{"lib/demo.ex" => ["Elixir.Demo|sign/1"]}

      run = fn scope, hits ->
        FakeHarness.script(hits: hits)
        assert {:ok, run} = Engine.run(request(dir, config, %{scope: scope, cache: false}))
        run
      end

      none = fn _mutant -> [] end
      full = %{kind: :full, ref: nil, files: []}
      changed = %{kind: :changed, ref: "main", files: []}

      run.(full, fn _mutant -> [{:file, test}] end)
      mark = %{tests: :every_test, sources: ["lib/demo.ex"]}
      whole = %{Config.mutant_rules(config) => %{Index.content_hash(@test_file) => mark}}
      assert seen(dir)[test] == %{covered: covered, whole: whole}

      git!(dir, ["checkout", "-q", "-b", "work"])
      File.write!(Path.join(dir, test), @test_file <> "\n# weakened\n")
      git!(dir, ["commit", "-qam", "weaken"])

      run.(%{kind: :files, ref: nil, files: ["lib/demo.ex"]}, none)
      run.(%{kind: :since, ref: "HEAD", files: []}, none)
      first = run.(changed, none)
      assert first.mutants != []
      refute Map.has_key?(first.scope, :followed_by_name)
      assert length(run.(changed, none).mutants) == length(first.mutants)

      # Nor once the base holds the change.
      git!(dir, ["branch", "-f", "main", "work"])
      File.write!(Path.join(dir, "lib/demo.ex"), String.replace(@demo, ":other", ":negative"))
      run.(changed, none)
      assert seen(dir)[test] == %{covered: covered, whole: whole}
    end

    defp seen(dir), do: (dir |> Store.root() |> Layout.coverage_index_file() |> Index.read()).seen

    test "only a full run outside the inner lane knows a test whole, if it ran every test",
         %{tmp_dir: dir} do
      config = project(dir)
      hash = Index.content_hash(@test_file)
      test = "test/demo_test.exs"
      rules = Config.mutant_rules(config)
      full = %{kind: :full, ref: nil, files: []}

      run = fn extra, script ->
        FakeHarness.script(script)
        assert {:ok, _run} = Engine.run(request(dir, config, Map.put(extra, :cache, false)))

        assert seen(dir)[test].whole |> Map.keys() |> Enum.all?(&(&1 == rules))
        Map.new(Index.marks(seen(dir)[test], rules), fn {hash, mark} -> {hash, mark.tests} end)
      end

      assert run.(%{}, []) == %{}
      assert run.(%{scope: full, lane: :inner}, []) == %{}

      one = %{file: test, excluded?: false, tags: []}

      tests = %{
        {DemoTest, :"test sign"} => one,
        {DemoTest, :"test b"} => %{one | excluded?: true}
      }

      assert run.(%{scope: full}, tests: tests) == %{hash => :some_tests}
      assert run.(%{scope: full, max_mutants: 1}, []) == %{hash => :every_test}
    end

    # Review 0.6.0-461 N2: no probe sees which tests run the code of an unproven mutant.
    test "a full run whose build left a mutant unproven knows no test whole",
         %{tmp_dir: dir} do
      config = project(dir)
      full = %{scope: %{kind: :full, ref: nil, files: []}, cache: false}

      # The build gives up on the mutants `unproven?` picks.
      run = fn extra, status, unproven? ->
        FakeHarness.script(
          build: fn root, inputs, opts ->
            {:ok, build} = FakeHarness.default_build(root, inputs, opts)
            {stopped, good} = Enum.split_with(build.mutants, unproven?)
            excluded = Enum.map(stopped, &%{mutant: &1, status: status, reason: "why"})
            {:ok, %{build | mutants: good, excluded: excluded}}
          end
        )

        assert {:ok, _run} = Engine.run(request(dir, config, Map.merge(full, extra)))
        for {:warning, %{code: :index_not_whole} = warning} <- events(), do: warning
      end

      whole = fn -> seen(dir)["test/demo_test.exs"].whole end
      File.write!(Path.join(dir, "lib/op.ex"), "defmodule Op do\n  def f(x), do: x + 1\nend\n")
      op? = &(&1.file == "lib/op.ex")

      assert [warning] = run.(%{}, :unproven, op?)
      assert whole.() == %{}
      assert warning.message =~ "the build left mutants of Op.f/1 in lib/op.ex unproven"

      # Not told of by a run that could not know one whole anyway.
      assert run.(%{lane: :inner}, :unproven, op?) == []

      assert run.(%{scope: %{full.scope | kind: :files, files: ["lib/op.ex"]}}, :unproven, op?) ==
               []

      # One that does not compile is never scored, so no gate misses it.
      assert run.(%{}, :compile_error, op?) == []
      assert map_size(whole.()) == 1

      # Nor when its function has a proven mutant: a test may run the one and not the other.
      File.rm_rf!(Path.join(dir, "_build/juggernaut/coverage"))
      [[_root, [%{mutants: [first | _]} | _], _opts] | _] = calls(:build)
      assert [_warning] = run.(%{}, :unproven, &(&1.key == first.key))
      assert whole.() == %{}
    end

    test "the warning of an index not whole names five functions and counts the rest",
         %{tmp_dir: dir} do
      config = project(dir)
      full = %{scope: %{kind: :full, ref: nil, files: []}, cache: false}

      FakeHarness.script(
        build: fn root, inputs, opts ->
          {:ok, build} = FakeHarness.default_build(root, inputs, opts)
          {stopped, good} = Enum.split_with(build.mutants, &(&1.file == "lib/op.ex"))
          excluded = Enum.map(stopped, &%{mutant: &1, status: :unproven, reason: "why"})
          {:ok, %{build | mutants: good, excluded: excluded}}
        end
      )

      for {count, rest} <- [{5, ""}, {7, " and 2 more"}] do
        functions = for n <- count..1//-1, do: "  def f#{n}(x), do: x + 1\n"
        File.write!(Path.join(dir, "lib/op.ex"), "defmodule Op do\n#{functions}end\n")
        assert {:ok, _run} = Engine.run(request(dir, config, full))

        assert [message] =
                 for({:warning, %{code: :index_not_whole, message: m}} <- events(), do: m)

        named = Enum.map_join(1..5, ", ", &"Op.f#{&1}/1 in lib/op.ex")
        assert message =~ "the build left mutants of #{named}#{rest} unproven"
      end
    end

    # A run the cache answers boots no pool, so it would never make the index whole.
    test "a full run probes for a whole index even when the cache has every result",
         %{tmp_dir: dir} do
      config = project(dir)
      # A gate verifies its cached kills on a pool (HOL-610); with that off, a run the
      # cache answers boots none.
      request = request(dir, config, %{verify?: false})
      full = %{request | scope: %{kind: :full, ref: nil, files: []}}

      pooled? = fn request ->
        FakeHarness.script()
        assert {:ok, _run} = Engine.run(request)
        :start_pool in FakeHarness.call_names()
      end

      assert pooled?.(request)
      refute pooled?.(request)
      assert pooled?.(full)
      marks = Index.marks(seen(dir)["test/demo_test.exs"], Config.mutant_rules(config))
      assert [%{tests: :every_test}] = Map.values(marks)
      refute pooled?.(full)
    end

    test "a full-scope run warns of a route that matched no call", %{tmp_dir: dir} do
      config = project(dir, ~S|[core: [Demo], raw_calls: [{Nope, :never}]]|)
      FakeHarness.script()

      assert {:ok, run} =
               Engine.run(request(dir, config, %{scope: %{kind: :full, ref: nil, files: []}}))

      assert [{:warning, %{code: :unused_route, message: message}}] =
               for({:warning, _} = e <- events(), do: e)

      assert message == "route {Nope, :never} matched no call"
      refute Map.has_key?(run.scope, :unmatched_core)
    end

    test "lock?: false neither takes nor needs the lock", %{tmp_dir: dir} do
      config = project(dir)
      store = Store.root(dir)
      {:ok, _} = Layout.ensure(store)
      File.write!(Layout.lock_file(store), "not a lock")
      FakeHarness.script()

      assert {:ok, _run} = Engine.run(request(dir, config, %{lock?: false}))
      assert File.read!(Layout.lock_file(store)) == "not a lock"
    end
  end

  describe "the mark of a run that is not recorded yet (HOL-608)" do
    defp marked_at_start(dir, config, extra) do
      me = self()

      on_event = fn
        {:run_started, run} -> send(me, {:mark, run.id, Unfinished.latest(Store.root(dir))})
        _event -> :ok
      end

      result = Engine.run(request(dir, config, Map.put(extra, :on_event, on_event)))
      assert_received {:mark, id, mark}
      {result, id, mark}
    end

    test "is there from its start until it is recorded, also under a server's lock", %{
      tmp_dir: dir
    } do
      config = project(dir)
      store = Store.root(dir)
      FakeHarness.script()

      assert {{:ok, run}, id, %{run_id: id, state: :unknown}} = marked_at_start(dir, config, %{})
      assert run.id == id
      assert Unfinished.latest(store) == nil

      {:ok, lock} = Lock.acquire(store, "server-1")
      FakeHarness.script()
      extra = %{lock?: false, scope: %{kind: :files, ref: nil, files: ["test/demo_test.exs"]}}
      assert {_result, id, %{run_id: id, state: :unknown}} = marked_at_start(dir, config, extra)
      Lock.release(lock)
    end

    test "goes with a refused run, and stays when the run could not be recorded", %{tmp_dir: dir} do
      config = project(dir)
      store = Store.root(dir)
      FakeHarness.script()

      refused = %{inventory_filter: fn _inventory -> {:error, Error.usage("no")} end}
      assert {{:error, %{type: :usage}}, _id, %{}} = marked_at_start(dir, config, refused)
      assert Unfinished.latest(store) == nil

      # The run's own files cannot be written where this directory is.
      me = self()

      blocked = fn
        {:run_started, run} ->
          send(me, {:id, run.id})
          File.mkdir_p!(Layout.mutants_file(store, run.id))

        _event ->
          :ok
      end

      assert {:error, %{type: :infrastructure}} =
               Engine.run(request(dir, config, %{on_event: blocked}))

      assert_received {:id, id}
      assert %{run_id: ^id, state: :stopped} = Unfinished.latest(store)
    end

    test "is not made for a run that records nothing", %{tmp_dir: dir} do
      config = project(dir)
      FakeHarness.script()
      assert {{:ok, _run}, _id, nil} = marked_at_start(dir, config, %{record?: false})
    end
  end

  describe "the jobs" do
    test "the inner lane runs no control, writes no footprint and fails fast", %{tmp_dir: dir} do
      config = project(dir)
      FakeHarness.script()
      {:ok, run} = Engine.run(request(dir, config, %{lane: :inner}))

      opts = jobs_opts()
      assert opts[:control?] == false
      assert opts[:footprint?] == false
      assert {mutants, results, ^config} = opts[:fail_fast]
      assert Enum.map(mutants, & &1.id) == Enum.map(run.mutants, & &1.id)
      assert is_map(results)
      assert calls(:reconfirm) == []
      refute :cache in phase_names(run)
      assert run.summary.cache_written.reason == "the inner lane only reads the cache"
    end

    test "the inner lane runs every mutant past one the build left unproven (D-1)",
         %{tmp_dir: dir} do
      config = project(dir)

      FakeHarness.script(
        build: fn root, inputs, opts ->
          {:ok, build} = FakeHarness.default_build(root, inputs, opts)
          [stopped | good] = build.mutants
          reason = "its function cannot be lifted: function name :<~> cannot be lifted"

          {:ok,
           %{
             build
             | mutants: good,
               excluded: [%{mutant: stopped, status: :unproven, reason: reason}]
           }}
        end
      )

      {:ok, run} = Engine.run(request(dir, config, %{lane: :inner}))

      # The fail-fast check the jobs get has not failed before any mutant runs.
      assert {mutants, results, ^config} = jobs_opts()[:fail_fast]
      refute Juggernaut.Verdict.failed_already?(mutants, results, config)

      # Every other mutant ran, and the unproven rule fails the run at the end.
      assert run.summary.counts.pending == 0
      assert run.summary.counts.unproven == 1
      assert [%{rule: :unproven, file: "lib/demo.ex"}] = run.summary.failures
      assert run.summary.verdict == :fail and run.summary.advisory?
    end

    test "fail_fast: false turns it off in the inner lane", %{tmp_dir: dir} do
      config = project(dir)
      FakeHarness.script()
      {:ok, _run} = Engine.run(request(dir, config, %{lane: :inner, fail_fast: false}))
      assert jobs_opts()[:fail_fast] == nil
    end

    test "--max-mutants and the budget's remainder go to the jobs", %{tmp_dir: dir} do
      config = project(dir)
      FakeHarness.script()

      {:ok, _run} =
        Engine.run(request(dir, config, %{max_mutants: 2, budget_ms: 600_000, cache: false}))

      opts = jobs_opts()
      assert opts[:max_mutants] == 2
      assert opts[:budget_ms] in 1..600_000
      assert opts[:budget_ms] > 590_000
    end

    test "a budget already spent leaves the jobs none", %{tmp_dir: dir} do
      config = project(dir)
      FakeHarness.script()
      {:ok, _run} = Engine.run(request(dir, config, %{budget_ms: 0}))
      assert jobs_opts()[:budget_ms] == 0
    end

    test "a core survivor is reconfirmed, and told once with its final result", %{tmp_dir: dir} do
      config = project(dir)
      me = self()

      FakeHarness.script(
        verdict: fn _job -> :survived end,
        reconfirm: fn plan, workers, results, opts ->
          send(me, {:reconfirm, plan, workers, results, opts})

          for {id, %Result{status: :survived}} <- results,
              do: %Result{
                mutant_id: id,
                status: :killed,
                kill_kind: :assertion,
                selection: :tests
              }
        end
      )

      {:ok, run} = Engine.run(request(dir, config))

      assert_received {:reconfirm, plan, [{1, :fake_worker}], results, opts}
      assert length(plan.jobs) == length(run.mutants)
      assert map_size(results) == length(run.mutants)
      assert opts[:max_mutants] == nil
      assert opts[:fail_fast] == nil
      assert opts[:footprint?] == false
      assert opts[:control?] == true
      assert opts[:on_result] == (&Juggernaut.Runner.ignore/1)

      assert statuses(run) == [:killed]
      assert run.summary.verdict == :pass

      told = for {:mutant, mutant, result} <- events(), do: {mutant.id, result.status}
      assert Enum.sort(told) == Enum.sort(Enum.map(run.mutants, &{&1.id, :killed}))
    end

    test "reconfirm?: false keeps a core survivor and tells it as it comes", %{tmp_dir: dir} do
      config = project(dir)
      FakeHarness.script(verdict: fn _job -> :survived end)
      {:ok, run} = Engine.run(request(dir, config, %{reconfirm?: false}))

      assert calls(:reconfirm) == []
      assert statuses(run) == [:survived]
      told = for {:mutant, _mutant, result} <- events(), do: result.status
      assert told == List.duplicate(:survived, length(run.mutants))
    end

    test "recycles of this run's workers are told and recorded", %{tmp_dir: dir} do
      config = project(dir)
      counter = :counters.new(1, [])

      FakeHarness.script(
        stats: fn _worker ->
          :counters.add(counter, 1, 1)

          case :counters.get(counter, 1) do
            1 ->
              %{recycles: [%{worker: 1, reason: "old", at: 0}]}

            _ ->
              %{
                recycles: [
                  %{worker: 1, reason: "old", at: 0},
                  %{worker: 1, reason: "drift", at: 1}
                ]
              }
          end
        end
      )

      {:ok, run} = Engine.run(request(dir, config))

      assert run.recycles == [%{worker: 1, reason: "drift"}]

      assert [{:worker, %{worker: 1, state: :recycled, reason: "drift", duration_ms: nil}}] =
               for({:worker, _} = e <- events(), do: e)
    end
  end

  describe "the server's warm pool" do
    test "is reloaded before the jobs and never stopped", %{tmp_dir: dir} do
      config = project(dir)
      me = self()

      FakeHarness.script(
        workers: fn _pool -> [{1, :w1}, {2, :w2}] end,
        await: fn _pool -> {:ok, %{1 => FakeHarness.info(), 2 => FakeHarness.info()}} end
      )

      provider = fn request ->
        send(me, {:provided, request.root})
        {:ok, :warm_pool}
      end

      {:ok, run} = Engine.run(request(dir, config, %{pool: provider}))

      assert_received {:provided, ^dir}
      assert calls(:start_pool) == []
      assert calls(:stop_pool) == []
      assert calls(:reload) == [[:w1], [:w2]]
      assert length(calls(:await)) == 2
      assert run.workers == 2
    end

    test "a worker that cannot reload stops the run", %{tmp_dir: dir} do
      config = project(dir)
      failure = Error.infrastructure("reload failed", %{category: "pool", retry: true})

      FakeHarness.script(
        workers: fn _pool -> [{1, :w1}, {2, :w2}] end,
        reload: fn
          :w1 -> {:error, failure}
          :w2 -> :ok
        end
      )

      assert {:error, %Error{message: "reload failed"}} =
               Engine.run(request(dir, config, %{pool: fn _ -> {:ok, :warm} end}))

      assert calls(:reload) == [[:w1]]
      assert length(calls(:await)) == 1
    end

    # HOL-610, round 7: a warm worker can measure on old state in ways no recycle covers
    # (a module moved between files, a persisted attribute), so only fresh boots write.
    test "a run on a reused pool reads the cache and writes nothing", %{tmp_dir: dir} do
      config = project(dir)
      FakeHarness.script()
      {:ok, warm} = Engine.run(request(dir, config, %{pool: fn _ -> {:ok, :warm, :reused} end}))

      assert warm.summary.cache_written == %{
               written: false,
               entries: 0,
               reason: "a warm run does not write the cache"
             }

      # A provider that does not say is taken as reused.
      FakeHarness.script()
      {:ok, unsaid} = Engine.run(request(dir, config, %{pool: fn _ -> {:ok, :warm} end}))
      assert unsaid.summary.cache_written.reason == "a warm run does not write the cache"

      FakeHarness.script()
      {:ok, cold} = Engine.run(request(dir, config))
      assert cold.summary.counts.reused == 0
      assert cold.summary.cache_written.written

      # It still reads, and writes neither the coverage index nor the warm record: the
      # cold run wrote both, and a reused pool's run, which probes, would write them again.
      index = Layout.coverage_index_file(Store.root(dir))
      warm_record = Layout.coverage_warm_file(Store.root(dir))
      assert File.exists?(index) and File.exists?(warm_record)
      File.rm!(index)
      File.rm!(warm_record)
      FakeHarness.script()

      {:ok, read} =
        Engine.run(
          request(dir, config, %{pool: fn _ -> {:ok, :warm, :reused} end, verify?: false})
        )

      assert read.summary.counts.reused == length(cold.mutants)
      refute File.exists?(index)
      refute File.exists?(warm_record)
    end

    # HOL-610, round 7d: every run on a reused pool says so, in any lane and with the cache
    # off, so the sign holds as the docs give it.
    test "a run on a reused pool says it wrote nothing as warm, in any lane", %{tmp_dir: dir} do
      config = project(dir)
      warm = %{pool: fn _ -> {:ok, :warm, :reused} end}

      for extra <- [%{lane: :inner}, %{lane: :release}, %{cache: false}] do
        FakeHarness.script()
        {:ok, run} = Engine.run(request(dir, config, Map.merge(warm, extra)))

        assert {extra, run.summary.cache_written.reason} ==
                 {extra, "a warm run does not write the cache"}
      end
    end

    test "a run on a pool booted fresh for it writes as a cold run does", %{tmp_dir: dir} do
      config = project(dir)
      FakeHarness.script()
      {:ok, fresh} = Engine.run(request(dir, config, %{pool: fn _ -> {:ok, :warm, :fresh} end}))
      assert fresh.summary.cache_written.written
      assert calls(:stop_pool) == []
    end

    test "a provider's error stops the run", %{tmp_dir: dir} do
      config = project(dir)
      failure = Error.infrastructure("no server pool", %{category: "server", retry: true})
      FakeHarness.script()

      assert {:error, %Error{message: "no server pool"}} =
               Engine.run(request(dir, config, %{pool: fn _ -> {:error, failure} end}))
    end
  end

  describe "the release lane" do
    test "reuses nothing, writes no cache and honours no warm-safe declaration", %{tmp_dir: dir} do
      config = project(dir)
      File.write!(Path.join(dir, ".juggernaut.warm_safe.json"), "not json")
      git!(dir, ["add", "."])
      git!(dir, ["commit", "-qm", "warm safe"])
      FakeHarness.script()

      {:ok, run} = Engine.run(request(dir, config, %{lane: :release}))
      assert run.summary.verdict == :pass
      assert run.summary.reused.miss == nil
      assert run.summary.cache_written.reason =~ "release lane"
      refute Enum.any?(events(), &match?({:reuse, _}, &1))
    end

    test "a gate run reads the warm-safe declarations", %{tmp_dir: dir} do
      config = project(dir)
      File.write!(Path.join(dir, ".juggernaut.warm_safe.json"), "not json")
      FakeHarness.script()
      assert {:error, %Error{}} = Engine.run(request(dir, config))
      assert {:ok, _run} = Engine.run(request(dir, config, %{warm_safe: false}))
    end
  end

  describe "check/1" do
    setup %{tmp_dir: dir} do
      config = project(dir)
      FakeHarness.script(verdict: fn _job -> :survived end)
      {:ok, run} = Engine.run(request(dir, config, %{reconfirm?: false}))
      _ = events()
      %{config: config, previous: run}
    end

    defp check(dir, config, ids, extra \\ %{}) do
      Engine.check(
        Map.merge(%{root: dir, config: config, ids: ids, env: %{}, harness: FakeHarness}, extra)
      )
    end

    test "runs the named mutants again, the gate's way, recording nothing", %{
      tmp_dir: dir,
      config: config,
      previous: previous
    } do
      [a, b | _] = previous.mutants
      FakeHarness.script()
      runs_before = History.read(Store.root(dir)).records

      assert {:ok, %{mutants: mutants, results: results, boot_lane: nil}} =
               check(dir, config, [b.id, a.id])

      assert Enum.map(mutants, & &1.key) == [b.key, a.key]
      assert Map.keys(results) |> Enum.sort() == Enum.sort([a.id, b.id])
      assert Enum.all?(Map.values(results), &(&1.status == :killed))

      [jobs, _workers, opts] = one_call(:run_jobs)
      assert Enum.sort(Enum.map(jobs, & &1.mutant.key)) == Enum.sort([a.key, b.key])
      assert opts[:control?] == true
      assert opts[:fail_fast] == nil
      assert calls(:reconfirm) == []
      [pool_opts] = one_call(:start_pool)
      assert pool_opts[:size] <= 2
      assert History.read(Store.root(dir)).records == runs_before
    end

    test "with --workers, at most that many and never more than the mutants", %{
      tmp_dir: dir,
      config: config,
      previous: previous
    } do
      [a | _] = previous.mutants
      FakeHarness.script()
      {:ok, _} = check(dir, config, [a.id], %{workers: 4})
      [pool_opts] = one_call(:start_pool)
      assert pool_opts[:size] == 1
    end

    test "an unknown id is a usage error naming it", %{tmp_dir: dir, config: config} do
      FakeHarness.script()
      assert {:error, %Error{type: :usage} = error} = check(dir, config, ["zzzzzzz"])
      assert error.message == ~s(unknown mutant id "zzzzzzz")
      assert error.details == %{id: "zzzzzzz"}
      assert FakeHarness.calls() == []
    end

    test "a mutant whose code changed no longer exists", %{
      tmp_dir: dir,
      config: config,
      previous: previous
    } do
      [a | _] = previous.mutants

      File.write!(
        Path.join(dir, "lib/demo.ex"),
        "defmodule Demo do\n  def other(n), do: n + 1\nend\n"
      )

      FakeHarness.script()

      assert {:error, %Error{type: :usage} = error} = check(dir, config, [a.id])

      assert error.message ==
               "#{a.id} no longer exist (their code changed); run mix juggernaut again"
    end

    test "with no recorded run there is nothing to check", %{tmp_dir: dir, config: config} do
      File.rm_rf!(Path.join(Store.root(dir), "runs"))
      File.rm_rf!(Path.join(Store.root(dir), "history"))
      FakeHarness.script()

      assert {:error, %Error{type: :usage} = error} = check(dir, config, ["x"])

      assert error.message ==
               "there is no recorded run to check mutants of; run mix juggernaut first"
    end

    test "an invalid request is a usage error", %{tmp_dir: dir, config: config} do
      assert {:error, %Error{type: :usage}} = check(dir, config, ["x"], %{lane: :gate})
    end
  end

  test "an invalid run request is a usage error before anything runs", %{tmp_dir: dir} do
    config = project(dir)
    FakeHarness.script()
    assert {:error, %Error{type: :usage}} = Engine.run(request(dir, config, %{bogus: 1}))
    assert FakeHarness.calls() == []
  end

  test "a killed result's test is the next run's killer", %{tmp_dir: dir} do
    config = project(dir)
    FakeHarness.script()
    {:ok, run} = Engine.run(request(dir, config, %{cache: false}))
    FakeHarness.script()
    {:ok, _again} = Engine.run(request(dir, config, %{cache: false}))
    [jobs, _, _] = one_call(:run_jobs)
    [m | _] = run.mutants
    job = Enum.find(jobs, &(&1.mutant.key == m.key))
    assert %TestRef{} = run.results[m.id].killed_by
    assert job.strike == [FakeHarness.test_id()] or job.tests |> hd() == FakeHarness.test_id()
  end

  describe "the boot lane" do
    @second {DemoTest, :"test other"}

    defp boot_script(overrides \\ %{}) do
      tests = %{
        FakeHarness.test_id() => %{file: "test/demo_test.exs", excluded?: false, tags: []},
        @second => %{file: "test/demo_test.exs", excluded?: false, tags: []}
      }

      # The first mutant's site runs at boot, and the first test runs it again after.
      FakeHarness.script(Map.merge(%{tests: tests, boot_sites: [1]}, Map.new(overrides)))
    end

    defp boot_mutant(run), do: Enum.find(run.mutants, &(&1.switch == 1))

    test "decides a boot-set mutant on a fresh worker, its warm kill's tests first", %{
      tmp_dir: dir
    } do
      config = project(dir)
      boot_script()
      {:ok, run} = Engine.run(request(dir, config))
      mutant = boot_mutant(run)
      id = mutant.id

      assert phase_names(run) ==
               [:prepare, :plan, :mutate, :compile, :pool_boot, :probe, :mutants, :boot_lane] ++
                 [:cache, :report]

      # The baseline runs the whole suite when a mutant goes to the boot lane.
      [_workers, tests, _opts] = one_call(:baseline)
      assert Enum.sort(tests) == Enum.sort([FakeHarness.test_id(), @second])

      [[main_jobs, _, _], [boot_jobs, slots, boot_opts]] = calls(:run_jobs)

      assert [%{mutant: %{id: ^id}}] = Enum.filter(main_jobs, &Map.get(&1, :warm_first, false))

      assert [job] = boot_jobs
      assert slots == [{:boot, 1}]
      assert boot_opts[:max_mutants] == nil
      assert boot_opts[:control?] == true
      assert boot_opts[:footprint?] == true

      assert job.mutant.id == id
      assert job.selection == :boot
      assert job.strike == nil
      assert job.cost_ms == 0
      assert Enum.sort(job.tests) == Enum.sort([FakeHarness.test_id(), @second])

      assert job.reason ==
               "it runs while the app starts or the tests load; on a warm worker 1 test " <>
                 "killed it, so its tests ran first here (a warm kill is no verdict: the app " <>
                 "booted with the mutant off)"

      lane = job.boot
      assert lane[:strike] == [FakeHarness.test_id()]
      assert Enum.sort(lane[:tests]) == Enum.sort(job.tests)
      assert lane[:seed] == 7

      assert lane[:files] == %{
               FakeHarness.test_id() => "test/demo_test.exs",
               @second => "test/demo_test.exs"
             }

      assert lane[:integration] == []
      assert is_integer(lane[:timeout_ms]) and is_integer(lane[:deadline_ms])
      assert Map.new(lane[:slot_env].(2))["MIX_TEST_PARTITION"] =~ "jgboot2"
      worker = lane[:worker]
      assert worker[:sandbox] == Path.join(dir, "_build/juggernaut/sandbox")
      assert worker[:schedulers] == config.worker_schedulers
      assert worker[:boot].lasting == config.lasting_supervisors
      assert Map.new(worker[:env])["MIX_TEST_PARTITION"] =~ "jgboot1"

      assert {:boot_lane, %{jobs: 1, concurrency: 1, reason: reason}} =
               Enum.find(events(), &match?({:boot_lane, _}, &1))

      assert reason =~ "1 at once"

      assert %{
               boot_set: 1,
               warm_tried: 1,
               warm_killed: 1,
               warm_ms: 5,
               boot_lane: 1,
               strike_killed: 1,
               concurrency: 1,
               reason: ^reason,
               warm: warm
             } = run.boot_lane

      assert %{^id => %{status: :killed, hash: hash}} = warm
      assert is_binary(hash)
      assert run.results[id].status == :killed
    end

    test "a warm attempt that survives gives no strike", %{tmp_dir: dir} do
      config = project(dir)

      boot_script(
        verdict: fn job -> if Map.get(job, :warm_first), do: :survived, else: :killed end
      )

      {:ok, run} = Engine.run(request(dir, config))
      id = boot_mutant(run).id

      [_main, [[job], _slots, _opts]] = calls(:run_jobs)
      refute Keyword.has_key?(job.boot, :strike)
      assert job.reason =~ "on a warm worker 1 test ran without killing it"
      assert %{warm_tried: 1, warm_killed: 0, strike_killed: 0} = run.boot_lane
      assert %{^id => %{status: :survived}} = run.boot_lane.warm
    end

    test "a gate run settles a warm-safe function's boot-set mutant on a warm worker", %{
      tmp_dir: dir
    } do
      config = project(dir)
      boot_script()
      {:ok, first} = Engine.run(request(dir, config, %{cache: false}))
      mutant = boot_mutant(first)
      function = WarmSafe.function_key(mutant)

      declaration = %{
        "format" => 1,
        "entries" => [
          %{
            "function" => function,
            "file" => mutant.file,
            "function_hash" => Footprint.resolve(Footprint.file(@demo), function),
            "reason" => "reads its config at boot only",
            "ack" => %{"by" => "owner", "at" => "2026-12-05"}
          }
        ]
      }

      File.write!(Path.join(dir, WarmSafe.file_name()), Jason.encode!(declaration))
      _ = FakeHarness.calls()
      boot_script()
      {:ok, run} = Engine.run(request(dir, config, %{cache: false}))

      assert [[jobs, _slots, _opts]] = calls(:run_jobs)
      assert [job] = Enum.filter(jobs, &(&1.mutant.id == mutant.id))
      assert job.selection == :warm_first and job.reason =~ "declared warm-safe"
      refute Map.get(job, :warm_first, false)
      refute :boot_lane in phase_names(run)
    end

    test "a boot kill by a test outside the strike is not the strike's", %{tmp_dir: dir} do
      config = project(dir)

      boot_script(
        run_jobs: fn jobs, workers, opts ->
          outcome = FakeHarness.default_run_jobs(jobs, workers, opts)

          case jobs do
            [%{selection: :boot} | _] ->
              other = %TestRef{
                id: "test/demo_test.exs:4",
                module: DemoTest,
                name: :"test other",
                file: "test/demo_test.exs",
                line: 4
              }

              results = Map.new(outcome.results, fn {id, r} -> {id, %{r | killed_by: other}} end)
              %{outcome | results: results}

            _main ->
              outcome
          end
        end
      )

      {:ok, run} = Engine.run(request(dir, config))
      assert %{warm_killed: 1, strike_killed: 0} = run.boot_lane
    end

    test "with spares each slot's held worker parks the next VM, and is stopped", %{
      tmp_dir: dir
    } do
      config = project(dir, "[core: [Demo], spares: true]")
      boot_script()
      {:ok, _run} = Engine.run(request(dir, config))

      [[slots, lane_opts]] = calls(:start_held)
      assert slots == [1]
      assert lane_opts[:strike] == [FakeHarness.test_id()]
      assert [[%{1 => :held}]] = calls(:stop_held)
      [_main, [[job], _slots, _opts]] = calls(:run_jobs)
      assert job.boot[:held] == %{1 => :held}
    end

    test "with no room in the connection budget the boot lane does not run", %{tmp_dir: dir} do
      config = project(dir, "[core: [Demo], connections: [budget: 2, per_worker: 2]]")
      boot_script()
      {:ok, run} = Engine.run(request(dir, config, %{pool: fn _ -> {:ok, :warm} end}))
      id = boot_mutant(run).id

      assert [_main] = calls(:run_jobs)

      assert %Result{status: :pending, selection: :boot, reason: "not run: " <> why} =
               run.results[id]

      assert why =~ "leaves no room for a boot worker"
      assert %{boot_lane: 1, concurrency: 0} = run.boot_lane
    end

    test "when the main jobs stopped, the boot lane does not run", %{tmp_dir: dir} do
      config = project(dir)

      boot_script(
        run_jobs: fn jobs, workers, opts ->
          %{FakeHarness.default_run_jobs(jobs, workers, opts) | stopped: "the budget is spent"}
        end
      )

      {:ok, run} = Engine.run(request(dir, config, %{reconfirm?: false}))
      id = boot_mutant(run).id

      assert [_main] = calls(:run_jobs)

      assert %Result{status: :pending, selection: :boot, reason: "not run: the budget is spent"} =
               run.results[id]

      assert %{boot_lane: 0, concurrency: 0, reason: "not run: the budget is spent"} =
               run.boot_lane
    end

    test "--max-mutants leaves the boot lane what the main jobs did not use", %{tmp_dir: dir} do
      config = project(dir)
      boot_script()
      {:ok, run} = Engine.run(request(dir, config, %{max_mutants: 1}))
      id = boot_mutant(run).id

      assert [[_jobs, [{:boot, 1}], _opts]] =
               Enum.filter(calls(:run_jobs), fn [_jobs, slots, _] -> slots == [{:boot, 1}] end)

      assert %Result{status: :pending, reason: "not run: --max-mutants 1"} = run.results[id]
    end

    test "in the inner lane the boot lane runs without control", %{tmp_dir: dir} do
      config = project(dir)
      boot_script()
      {:ok, _run} = Engine.run(request(dir, config, %{lane: :inner}))
      [_main, [_jobs, _slots, opts]] = calls(:run_jobs)
      assert opts[:control?] == false
    end
  end

  describe "what each result tells" do
    defp told(events), do: for({:mutant, mutant, result} <- events, do: {mutant.id, result})

    test "ignored mutants are told as ignored", %{tmp_dir: dir} do
      config = project(dir)

      File.write!(
        Path.join(dir, "lib/demo.ex"),
        String.replace(
          @demo,
          "  def sign(_n)",
          "  # juggernaut:ignore not this one\n  def sign(_n)"
        )
      )

      git!(dir, ["commit", "-qam", "ignore"])
      FakeHarness.script()
      {:ok, run} = Engine.run(request(dir, config))

      ignored = for {id, %Result{status: :ignored}} <- run.results, do: id
      assert ignored != []
      told = told(events())
      for id <- ignored, do: assert({^id, %Result{status: :ignored}} = List.keyfind(told, id, 0))
      assert length(told) == length(run.mutants)
    end

    test "no_coverage and compile_error results are told", %{tmp_dir: dir} do
      config = project(dir)

      FakeHarness.script(
        hits: fn mutant ->
          if mutant.switch == 2, do: [], else: [{:test, FakeHarness.test_id()}]
        end,
        build: fn root, inputs, opts ->
          {:ok, build} = FakeHarness.default_build(root, inputs, opts)
          [bad | good] = build.mutants

          {:ok,
           %{
             build
             | mutants: good,
               excluded: [%{mutant: bad, status: :compile_error, reason: "no"}]
           }}
        end
      )

      {:ok, run} = Engine.run(request(dir, config))
      statuses = told(events()) |> Enum.map(fn {_id, r} -> r.status end) |> Enum.frequencies()
      assert statuses[:compile_error] == 1
      assert statuses[:no_coverage] == 1
      assert Enum.sum(Map.values(statuses)) == length(run.mutants)
    end

    test "a run the cache partly answers tells the reused results too", %{tmp_dir: dir} do
      config = project(dir)
      FakeHarness.script()
      {:ok, first} = Engine.run(request(dir, config))
      # Without the warm record the run boots its pool, and the cached results stand.
      File.rm!(Layout.coverage_warm_file(Store.root(dir)))
      _ = events()
      FakeHarness.script()
      {:ok, second} = Engine.run(request(dir, config, %{verify?: false}))

      assert :start_pool in FakeHarness.call_names()
      reused = for {id, %Result{reused_from: from}} <- second.results, from == first.id, do: id
      assert reused != []
      told = told(events())
      for id <- reused, do: assert({^id, %Result{reused_from: _}} = List.keyfind(told, id, 0))
      assert length(told) == length(second.mutants)
    end

    test "with no index of its own a run probes everything; the next reads the index", %{
      tmp_dir: dir
    } do
      config = project(dir)
      FakeHarness.script()
      {:ok, _first} = Engine.run(request(dir, config, %{cache: false}))
      FakeHarness.script()
      {:ok, _second} = Engine.run(request(dir, config, %{cache: false}))
      [_mutants, opts] = one_call(:coverage)
      assert %Juggernaut.Coverage.Index{} = opts[:index]
    end
  end

  describe "the size guard" do
    test "refuses a plan over plan_limit with an estimate from the history", %{tmp_dir: dir} do
      config = project(dir)

      FakeHarness.script(
        run_jobs: fn jobs, workers, opts ->
          Process.sleep(20)
          FakeHarness.default_run_jobs(jobs, workers, opts)
        end
      )

      {:ok, _first} = Engine.run(request(dir, config))
      FakeHarness.script()
      small = %{config | plan_limit: 1}

      assert {:error, %Error{type: :usage} = error} = Engine.run(request(dir, small))
      assert error.message =~ "more than plan_limit (1)"
      assert %{runs: 1} = error.details.estimate
      assert FakeHarness.calls() == []
    end

    # HOL-212: a widened plan over the limit says what widened it, and how to run it.
    test "refuses a widened plan over plan_limit with the widening warning and its remedy",
         %{tmp_dir: dir} do
      config = %{project(dir) | plan_limit: 1}
      widen!(dir, "mix.exs")
      FakeHarness.script()

      assert {:error, %Error{type: :usage} = error} =
               Engine.run(request(dir, config, %{scope: changed_scope()}))

      assert [%{code: :widened_to_core, message: "mix.exs changed, so " <> _}] =
               for({:warning, warning} <- events(), do: warning)

      assert error.message =~ "more than plan_limit (1)"
      assert error.message =~ "mix.exs changed, so the changed scope adds the core"
      assert error.message =~ "pass --size-ok to run it, or raise plan_limit"
      refute error.message =~ "--core"
      assert FakeHarness.calls() == []
    end

    test "--size-ok, or --max-mutants within the limit, runs it", %{tmp_dir: dir} do
      config = %{project(dir) | plan_limit: 1}
      FakeHarness.script()
      assert {:ok, _} = Engine.run(request(dir, config, %{size_ok: true}))
      assert {:ok, _} = Engine.run(request(dir, config, %{max_mutants: 1}))
    end
  end

  test "ignore errors come before ignore warnings, one line each", %{tmp_dir: dir} do
    config = project(dir)

    source = """
    defmodule Demo do
      # juggernaut:ignore[no_such_family] why
      def sign(n) when n > 0, do: :positive
      # juggernaut:ignore
      def sign(_n), do: :other
    end
    """

    File.write!(Path.join(dir, "lib/demo.ex"), source)
    FakeHarness.script()

    assert {:error, %Error{} = error} = Engine.run(request(dir, config, %{strict_ignores: true}))
    ["invalid ignore comments:", error_line | warning_lines] = String.split(error.message, "\n")
    assert error_line =~ ~r/^  lib\/demo.ex:4: /
    assert [_, _] = warning_lines
    assert Enum.all?(warning_lines, &(&1 =~ ~r/^  lib\/demo.ex:2: /))
    assert Enum.map(error.details.issues, & &1.line) == [4, 2, 2]
  end

  describe "the cache and the warm record" do
    test "a run that reads no cache keeps no warm record", %{tmp_dir: dir} do
      config = project(dir)
      FakeHarness.script()
      {:ok, _run} = Engine.run(request(dir, config, %{lane: :release}))
      refute File.exists?(Layout.coverage_warm_file(Store.root(dir)))
      {:ok, _run} = Engine.run(request(dir, config, %{cache: false}))
      refute File.exists?(Layout.coverage_warm_file(Store.root(dir)))
      {:ok, _run} = Engine.run(request(dir, config))
      assert File.exists?(Layout.coverage_warm_file(Store.root(dir)))
    end

    test "a change to any source under paths boots the pool again", %{tmp_dir: dir} do
      config = project(dir)
      FakeHarness.script()
      {:ok, _first} = Engine.run(request(dir, config))
      # Not in the scope, but code the app may run at boot.
      File.write!(Path.join(dir, "lib/other.ex"), "defmodule Other do\nend\n")
      git!(dir, ["add", "."])
      git!(dir, ["commit", "-qm", "other"])
      FakeHarness.script()
      {:ok, second} = Engine.run(request(dir, config, %{verify?: false}))
      assert :start_pool in FakeHarness.call_names()
      assert second.summary.counts.reused == length(second.mutants)
    end

    test "a warm record that cannot be written ends the run, as a filesystem error", %{
      tmp_dir: dir
    } do
      config = project(dir)
      warm = Layout.coverage_warm_file(Store.root(dir))
      FakeHarness.script()

      sabotage = fn inventory ->
        File.mkdir_p!(Path.join(warm, "blocked"))
        {:ok, inventory}
      end

      assert {:error, %Error{category: "filesystem", retry: false} = error} =
               Engine.run(request(dir, config, %{inventory_filter: sabotage}))

      assert error.message =~ "cannot write #{warm}: "
      assert {:ok, run} = Runs.load(Store.root(dir), error.details.run_id)
      assert List.last(phase_names(run)) == :probe
    end

    test "a path dependency changed during the run keeps it from writing the cache (HOL-174)",
         %{tmp_dir: dir} do
      # Only the path dependency's own check sees the change: no glob names its file.
      config = project(dir, ~s([core: [Demo], cache_inputs: ["none/*"]]))
      dep = Path.join(dir, "vendor/dep")
      File.mkdir_p!(Path.join(dep, "lib"))
      File.write!(Path.join(dep, "lib/dep.ex"), "defmodule Dep do end\n")
      git!(dir, ["add", "."])
      git!(dir, ["commit", "-qm", "dep"])
      FakeHarness.script()

      change = fn inventory ->
        File.write!(Path.join(dep, "lib/dep.ex"), "defmodule Dep do def x, do: 1 end\n")
        {:ok, inventory}
      end

      assert {:ok, run} =
               Engine.run(request(dir, config, %{path_deps: [dep], inventory_filter: change}))

      assert %{written: false, reason: reason} = run.summary.cache_written

      assert reason ==
               "the tree changed during the run: uncommitted changes in vendor/dep/lib/dep.ex"
    end

    test "a path dependency outside the repository is warned of and named in the summary (F4)",
         %{tmp_dir: dir} do
      config = project(dir)
      outside = dir <> "-outside"
      on_exit(fn -> File.rm_rf!(outside) end)
      File.mkdir_p!(outside)
      # A lock to take over too: its warning comes first, as the run takes it first.
      store = Store.root(dir)
      {:ok, _} = Layout.ensure(store)
      File.write!(Layout.lock_file(store), "not a lock")
      FakeHarness.script()

      request = request(dir, config, %{path_deps: [outside], force_unlock: true})
      assert {:ok, run} = Engine.run(request)
      named = Path.relative_to(outside, dir, force: true)
      assert run.summary.reused.miss.unkeyed == [named]

      assert [
               {:warning, %{code: :lock_takeover}},
               {:warning, %{code: :path_dep_outside_repository, message: message}}
             ] = for({:warning, _} = event <- events(), do: event)

      assert message =~ "the path dependency #{named} is outside the git repository"
    end

    test "a cache_inputs glob that leaves the repository stops only a run that uses the cache (F3)",
         %{tmp_dir: dir} do
      config = project(dir, ~s([core: [Demo], cache_inputs: ["../../elsewhere/*"]]))
      FakeHarness.script()

      assert {:error, %Error{type: :config, category: "config"}} =
               Engine.run(request(dir, config))

      _ = events()

      # The release lane and --no-cache read no glob: they warn and run.
      for extra <- [%{lane: :release}, %{cache: false}] do
        FakeHarness.script()
        assert {:ok, _run} = Engine.run(request(dir, config, extra))

        assert {:warning, %{code: :cache_inputs_outside_repository}} =
                 Enum.find(events(), &match?({:warning, _warning}, &1))
      end
    end

    test "a cache that cannot be written ends the run after its cache phase", %{tmp_dir: dir} do
      config = project(dir)
      cache = Path.join(Store.root(dir), "cache")
      FakeHarness.script()

      sabotage = fn inventory ->
        File.rm_rf!(cache)
        File.write!(cache, "not a directory")
        {:ok, inventory}
      end

      assert {:error, %Error{type: :infrastructure} = error} =
               Engine.run(request(dir, config, %{inventory_filter: sabotage}))

      assert {:ok, run} = Runs.load(Store.root(dir), error.details.run_id)
      assert List.last(phase_names(run)) == :cache
    end

    test "a run whose files cannot be written returns the error unnamed", %{tmp_dir: dir} do
      config = project(dir)
      runs = Path.join(Store.root(dir), "runs")
      failure = Error.infrastructure("pool down", %{category: "pool", retry: true, run_id: "x"})
      FakeHarness.script(baseline: fn _, _, _ -> {:error, failure} end)

      sabotage = fn inventory ->
        File.rm_rf!(runs)
        File.write!(runs, "not a directory")
        {:ok, inventory}
      end

      assert {:error, ^failure} = Engine.run(request(dir, config, %{inventory_filter: sabotage}))
    end

    test "a recorded failure is named by the run that recorded it", %{tmp_dir: dir} do
      config = project(dir)
      failure = Error.infrastructure("pool down", %{category: "pool", retry: true, run_id: "old"})
      FakeHarness.script(baseline: fn _, _, _ -> {:error, failure} end)

      assert {:error, %Error{details: %{run_id: run_id}}} = Engine.run(request(dir, config))
      assert run_id != "old"
      assert {:ok, _run} = Runs.load(Store.root(dir), run_id)
    end
  end

  describe "the schedule" do
    @suite_test {OtherTest, :"test b"}
    @integration_test {AIntegrationTest, :"test a"}

    defp schedule_script(overrides) do
      tests = %{
        FakeHarness.test_id() => %{file: "test/demo_test.exs", excluded?: false, tags: []},
        @suite_test => %{file: "test/other_test.exs", excluded?: false, tags: []},
        @integration_test => %{
          file: "test/a_integration_test.exs",
          excluded?: false,
          tags: [:integration]
        }
      }

      FakeHarness.script(Map.merge(%{tests: tests}, Map.new(overrides)))
    end

    test "a hit no test owns runs the whole suite, sorted; integration tests in their lane", %{
      tmp_dir: dir
    } do
      config = project(dir)
      schedule_script(hits: fn _ -> [{:none, {:cast, "a cast"}}] end)
      {:ok, _run} = Engine.run(request(dir, config, %{cache: false}))

      [_workers, tests, _] = one_call(:baseline)
      assert tests == [FakeHarness.test_id(), @suite_test, @integration_test]

      [[job | _], _, _] = one_call(:run_jobs)
      assert job.selection == :suite
      # The suite in sorted order, its integration tests after.
      assert job.tests == [FakeHarness.test_id(), @suite_test, @integration_test]
      assert job.integration == [@integration_test]
      assert {_timeout, _deadline} = job.integration_timeouts
    end

    test "the baseline's durations time the jobs", %{tmp_dir: dir} do
      config = project(dir)

      FakeHarness.script(
        baseline: fn _w, tests, _o -> {:ok, %{durations: Map.new(tests, &{&1, 200_000_000})}} end
      )

      {:ok, _run} = Engine.run(request(dir, config, %{cache: false}))
      [[job | _], _, _] = one_call(:run_jobs)
      [min_ms: min_ms] = Keyword.take(config.timeout, [:min_ms])
      assert job.timeout_ms > min_ms
    end

    test "the coverage comes from the lowest worker's boot info", %{tmp_dir: dir} do
      config = project(dir)
      second = %{FakeHarness.info() | tests: %{}}

      FakeHarness.script(
        workers: fn _ -> [{1, :w1}, {2, :w2}] end,
        await: fn _ -> {:ok, %{2 => second, 1 => FakeHarness.info()}} end
      )

      {:ok, _run} = Engine.run(request(dir, config, %{cache: false}))
      [_mutants, opts] = one_call(:coverage)
      assert opts[:info] == FakeHarness.info()
    end

    test "the reconfirmation gets the plan's coverage and durations, uncapped", %{tmp_dir: dir} do
      config = project(dir)
      me = self()

      FakeHarness.script(
        verdict: fn _ -> :survived end,
        reconfirm: fn plan, _w, _r, opts ->
          send(me, {:reconfirm, plan, opts})
          []
        end
      )

      {:ok, _run} =
        Engine.run(request(dir, config, %{cache: false, max_mutants: 50, fail_fast: true}))

      assert_received {:reconfirm, plan, opts}
      assert %{index: %Juggernaut.Coverage.Index{}} = plan.coverage
      assert plan.durations == %{FakeHarness.test_id() => 1_000}
      assert opts[:max_mutants] == nil
      assert opts[:fail_fast] == nil
      assert jobs_opts()[:max_mutants] == 50
      assert jobs_opts()[:fail_fast] != nil
    end
  end

  describe "the request's extras" do
    test "extra worker options come after the run's own", %{tmp_dir: dir} do
      config = project(dir)
      FakeHarness.script(boot_sites: [1])
      {:ok, _run} = Engine.run(request(dir, config, %{worker_opts: [extra: 1]}))

      [pool_opts] = one_call(:start_pool)
      assert List.last(pool_opts) == {:extra, 1}
      assert pool_opts[:sandbox] == Path.join(dir, "_build/juggernaut/sandbox")

      [_main, [[job], _, _]] = calls(:run_jobs)
      assert List.last(job.boot[:worker]) == {:extra, 1}
      assert hd(job.boot[:worker]) == {:sandbox, Path.join(dir, "_build/juggernaut/sandbox")}
    end

    test "--workers caps the pool", %{tmp_dir: dir} do
      config = project(dir)
      FakeHarness.script()
      {:ok, _run} = Engine.run(request(dir, config, %{workers: 1}))
      [pool_opts] = one_call(:start_pool)
      assert pool_opts[:size] == 1
    end
  end

  test "the clock: phases start in order, in milliseconds, finish time to the ms", %{
    tmp_dir: dir
  } do
    config = project(dir)

    FakeHarness.script(
      build: fn root, inputs, opts ->
        Process.sleep(50)
        FakeHarness.default_build(root, inputs, opts)
      end
    )

    {:ok, run} = Engine.run(request(dir, config, %{lane: :inner}))
    pool_boot = Enum.find(run.phases, &(&1.name == :pool_boot))
    assert pool_boot.started_ms in 50..19_999
    assert run.summary.wall_ms >= 50
    assert run.summary.advisory? == true
    assert {_us, 3} = run.finished_at.microsecond
  end

  test "an answered run's probe is timed from its own start", %{tmp_dir: dir} do
    config = project(dir)
    FakeHarness.script()
    {:ok, _first} = Engine.run(request(dir, config))

    FakeHarness.script(
      build: fn root, inputs, opts ->
        Process.sleep(200)
        FakeHarness.default_build(root, inputs, opts)
      end
    )

    # The inner lane: a gate over cached kills boots a pool (HOL-610), so only here does
    # the cache answer the run whole, with no pool.
    {:ok, second} = Engine.run(request(dir, config, %{lane: :inner}))
    refute :start_pool in FakeHarness.call_names()
    {before, [probe, next | _]} = Enum.split_while(second.phases, &(&1.name != :probe))
    assert before != []
    assert probe.started_ms >= 200
    # Ends by the time the next phase starts (1 ms for rounding). Timed from the run's start
    # it would end at least 200 ms later; no fixed bound on its length holds on a loaded host.
    assert probe.started_ms + probe.duration_ms <= next.started_ms + 1
  end

  describe "the boot lane's bookkeeping" do
    test "a run's own pool has stopped, so the lane may use the pool's size", %{tmp_dir: dir} do
      config = project(dir)
      boot_script()
      {:ok, run} = Engine.run(request(dir, config))

      assert run.boot_lane.reason ==
               "1 at once (1 mutant, a pool of 1): no connection budget is set, so as many " <>
                 "as the pool's workers, whose connections the pool's boot held at once"
    end

    test "a boot-set mutant keeps the next run on a pool", %{tmp_dir: dir} do
      config = project(dir)
      boot_script()
      {:ok, _first} = Engine.run(request(dir, config))
      boot_script()
      {:ok, second} = Engine.run(request(dir, config))
      assert :start_pool in FakeHarness.call_names()
      assert :boot_lane in phase_names(second)
    end

    test "each boot-lane result is told once; a core survivor there too", %{tmp_dir: dir} do
      config = project(dir)
      boot_script(verdict: fn job -> if job.selection == :boot, do: :survived, else: :killed end)
      {:ok, run} = Engine.run(request(dir, config, %{max_mutants: 50}))
      id = boot_mutant(run).id

      assert [%Result{status: :survived}] = for({:mutant, %{id: ^id}, r} <- events(), do: r)
      assert run.boot_lane.strike_killed == 0
      [_main, [_jobs, _slots, opts]] = calls(:run_jobs)
      assert opts[:max_mutants] == nil
    end

    test "a boot mutant left pending because the jobs stopped is not told", %{tmp_dir: dir} do
      config = project(dir)

      boot_script(
        run_jobs: fn jobs, workers, opts ->
          %{FakeHarness.default_run_jobs(jobs, workers, opts) | stopped: "the budget is spent"}
        end
      )

      {:ok, run} = Engine.run(request(dir, config, %{reconfirm?: false}))
      id = boot_mutant(run).id
      assert for({:mutant, %{id: ^id}, r} <- events(), do: r) == []
    end

    test "warm attempts add up; a pending one was not tried", %{tmp_dir: dir} do
      config = project(dir)

      boot_script(
        boot_sites: [1, 2, 3],
        run_jobs: fn jobs, workers, opts ->
          outcome = FakeHarness.default_run_jobs(jobs, workers, opts)

          case Enum.sort(Map.keys(outcome.deferred)) do
            [first | _] ->
              pending = %{outcome.deferred[first] | status: :pending, duration_ms: 0}
              %{outcome | deferred: Map.put(outcome.deferred, first, pending)}

            [] ->
              outcome
          end
        end
      )

      {:ok, run} = Engine.run(request(dir, config))

      assert %{boot_set: 3, warm_tried: 2, warm_killed: 2, warm_ms: 10} =
               Map.take(run.boot_lane, [:boot_set, :warm_tried, :warm_killed, :warm_ms])

      assert map_size(run.boot_lane.warm) == 2
    end

    test "the warm evidence carries the hash of the mutant's function", %{tmp_dir: dir} do
      config = project(dir)
      boot_script()
      {:ok, run} = Engine.run(request(dir, config))
      mutant = boot_mutant(run)

      hashes = Footprint.file(@demo)

      expected =
        Footprint.resolve(hashes, WarmSafe.function_key(mutant))

      assert %{hash: ^expected} = run.boot_lane.warm[mutant.id]

      refute expected ==
               Footprint.resolve(
                 Footprint.file(""),
                 WarmSafe.function_key(mutant)
               )
    end
  end

  describe "more of what a run tells" do
    test "an answered run's reused results are reused in telemetry; its uncovered told", %{
      tmp_dir: dir
    } do
      config = project(dir)

      hits = fn mutant ->
        if mutant.switch == 2, do: [], else: [{:test, FakeHarness.test_id()}]
      end

      FakeHarness.script(hits: hits)
      {:ok, _first} = Engine.run(request(dir, config))
      _ = events()
      FakeHarness.script(hits: hits)
      attach_telemetry([[:juggernaut, :mutant, :stop]])
      {:ok, second} = Engine.run(request(dir, config, %{lane: :inner}))

      assert FakeHarness.call_names() == [:build]
      stops = telemetry([:juggernaut, :mutant, :stop], second.id)
      assert length(stops) == length(second.mutants)
      reused = for {_m, %{reused?: true}} <- stops, do: true
      assert length(reused) == length(second.mutants) - 1

      told = for {:mutant, _mutant, result} <- events(), do: result.status
      assert Enum.frequencies(told)[:no_coverage] == 1
      assert length(told) == length(second.mutants)
    end

    test "the build gets the scope's files in order", %{tmp_dir: dir} do
      config = project(dir)
      File.write!(Path.join(dir, "lib/alpha.ex"), "defmodule Alpha do\n  def one, do: 1\nend\n")
      git!(dir, ["add", "."])
      git!(dir, ["commit", "-qm", "alpha"])
      FakeHarness.script()
      scope = %{kind: :files, ref: nil, files: ["lib/demo.ex", "lib/alpha.ex"]}
      {:ok, _run} = Engine.run(request(dir, config, %{scope: scope}))
      [_root, inputs, _opts] = one_call(:build)
      assert Enum.map(inputs, & &1.file) == ["lib/alpha.ex", "lib/demo.ex"]
    end

    test "a warm record's write error carries only its category, retry and run", %{
      tmp_dir: dir
    } do
      config = project(dir)
      warm = Layout.coverage_warm_file(Store.root(dir))
      FakeHarness.script()

      sabotage = fn inventory ->
        File.mkdir_p!(Path.join(warm, "blocked"))
        {:ok, inventory}
      end

      assert {:error, %Error{} = error} =
               Engine.run(request(dir, config, %{inventory_filter: sabotage}))

      assert Map.keys(error.details) == [:run_id]
    end
  end

  describe "the boot lane's tests" do
    test "every runnable test in sorted order, its integration tests in their lane", %{
      tmp_dir: dir
    } do
      config =
        project(
          dir,
          "[core: [Demo], test_lanes: [integration: [timeout: [multiplier: 3, min_ms: 99_000]]]]"
        )

      integration = {AIntegrationTest, :"test a"}

      tests = %{
        FakeHarness.test_id() => %{file: "test/demo_test.exs", excluded?: false, tags: []},
        {ZetaTest, :"test z"} => %{file: "test/zeta_test.exs", excluded?: false, tags: []},
        integration => %{file: "test/a_test.exs", excluded?: false, tags: [:integration]}
      }

      FakeHarness.script(tests: tests, boot_sites: [1])
      {:ok, _run} = Engine.run(request(dir, config))

      [_main, [[job], _slots, _opts]] = calls(:run_jobs)
      sorted = Enum.sort([FakeHarness.test_id(), {ZetaTest, :"test z"}, integration])
      assert job.tests == sorted
      assert job.boot[:tests] == sorted
      assert job.boot[:integration] == [integration]
      assert {timeout_ms, _deadline} = job.boot[:integration_timeouts]
      assert timeout_ms >= 99_000
      assert job.integration_timeouts == job.boot[:integration_timeouts]
    end
  end

  describe "check/1's pool and its gone mutants" do
    setup %{tmp_dir: dir} do
      config = project(dir, "[core: [Demo], workers: 3]")
      FakeHarness.script(verdict: fn _job -> :survived end)
      {:ok, run} = Engine.run(request(dir, config, %{reconfirm?: false}))
      _ = events()
      %{config: config, previous: run}
    end

    defp check_pool(dir, config, ids, workers) do
      FakeHarness.script()

      {:ok, _} =
        Engine.check(%{
          root: dir,
          config: config,
          ids: ids,
          env: %{},
          harness: FakeHarness,
          workers: workers
        })

      [pool_opts] = one_call(:start_pool)
      pool_opts[:size]
    end

    test "one worker per named mutant, at most --workers", %{
      tmp_dir: dir,
      config: config,
      previous: previous
    } do
      [a, b | _] = Enum.map(previous.mutants, & &1.id)
      assert check_pool(dir, config, [a, b], nil) == 2
      assert check_pool(dir, config, [a, b], 1) == 1
      assert check_pool(dir, config, [a, b], 5) == 2
    end

    test "names every mutant that is gone", %{tmp_dir: dir, config: config, previous: previous} do
      [a, b | _] = previous.mutants

      File.write!(
        Path.join(dir, "lib/demo.ex"),
        "defmodule Demo do\n  def other(n), do: n\nend\n"
      )

      FakeHarness.script()

      assert {:error, %Error{} = error} =
               Engine.check(%{
                 root: dir,
                 config: config,
                 ids: [a.id, b.id],
                 env: %{},
                 harness: FakeHarness
               })

      assert error.message ==
               "#{a.id}, #{b.id} no longer exist (their code changed); run mix juggernaut again"
    end
  end

  test "an empty plan after a recorded run looks nothing up", %{tmp_dir: dir} do
    config = project(dir)
    FakeHarness.script()
    {:ok, _first} = Engine.run(request(dir, config))
    FakeHarness.script()

    {:ok, run} =
      Engine.run(request(dir, config, %{inventory_filter: &{:ok, %{&1 | mutants: []}}}))

    assert phase_names(run) == [:prepare, :plan, :mutate, :report]
    assert FakeHarness.calls() == []
  end

  test "the jobs check the sandbox the run synced, as it was when they started (HOL-157)",
       %{tmp_dir: dir} do
    config = project(dir)
    test = self()

    FakeHarness.script(
      build: &synced_build/3,
      run_jobs: fn jobs, workers, opts ->
        check = opts[:sandbox_check]
        before = check.()
        mix_exs = Path.join(Juggernaut.Sandbox.dir(dir), "mix.exs")
        _ = File.rm(mix_exs)
        send(test, {:checked, before, check.(), File.exists?(mix_exs)})
        FakeHarness.default_run_jobs(jobs, workers, opts)
      end
    )

    {:ok, _run} = Engine.run(request(dir, config))
    assert_received {:checked, before, lost, back?}
    assert before == :ok
    assert lost == {:lost, ["mix.exs"], []}
    assert back?
    # The watch ends with the run, and leaves nothing beside the sandbox (HOL-166).
    sandbox = Juggernaut.Sandbox.dir(dir)
    assert Watch.check(sandbox) == 0
    refute File.exists?(sandbox <> "_keep")
  end

  # The build syncs the sandbox, as the compile does, before the pool and its watch start.
  defp synced_build(root, inputs, opts) do
    {:ok, _report} = Juggernaut.Sandbox.sync(root, git: fn _args, _dir -> {:ok, ""} end)
    FakeHarness.default_build(root, inputs, opts)
  end

  test "a file the coverage probe's tests removed is no job's loss (HOL-162)", %{tmp_dir: dir} do
    config = project(dir)
    File.mkdir_p!(Path.join(dir, "test/tmp"))
    File.write!(Path.join(dir, "test/tmp/.gitkeep"), "")
    gitkeep = Path.join(Juggernaut.Sandbox.dir(dir), "test/tmp/.gitkeep")
    test = self()

    FakeHarness.script(
      build: &synced_build/3,
      # The probe runs a test that cleans its scratch directory, placeholder and all.
      coverage: fn mutants, opts ->
        File.rm_rf!(Path.dirname(gitkeep))
        FakeHarness.default_coverage(mutants, opts)
      end,
      run_jobs: fn jobs, workers, opts ->
        send(test, {:checked, opts[:sandbox_check].()})
        FakeHarness.default_run_jobs(jobs, workers, opts)
      end
    )

    assert {:ok, run} = Engine.run(request(dir, config))
    assert_received {:checked, :ok}
    assert run.summary.exit_code == 0
    # Put back quietly by the watch, before the first job.
    assert File.exists?(gitkeep)
  end

  # HOL-177: the workers share one working directory, so ExUnit's `tmp/` of a `:tmp_dir`
  # test is shared, and two workers running the test at once break each other's files.
  describe "tests that write files, with more than one worker" do
    defp two_workers(overrides) do
      FakeHarness.script(
        Map.merge(
          %{
            workers: fn _pool -> [{1, :w1}, {2, :w2}] end,
            await: fn _pool -> {:ok, %{1 => FakeHarness.info(), 2 => FakeHarness.info()}} end
          },
          overrides
        )
      )
    end

    defp tmp_dir_tests,
      do: %{
        FakeHarness.test_id() => %{file: "test/demo_test.exs", excluded?: false, tags: [:tmp_dir]}
      }

    test "a :tmp_dir test the jobs run is warned of", %{tmp_dir: dir} do
      config = project(dir)
      two_workers(%{tests: tmp_dir_tests()})

      assert {:ok, _run} = Engine.run(request(dir, config))

      assert [{:warning, %{code: :tmp_dir, file: nil, line: nil, message: message}}] =
               for({:warning, _} = e <- events(), do: e)

      assert message ==
               "1 test the jobs run uses @tag :tmp_dir (in test/demo_test.exs), but the 2 " <>
                 "workers share one working directory and so one tmp/: two workers running " <>
                 "such a test at once break each other's files, which reads as false kills " <>
                 "or a flaky baseline. Run with --workers 1, or give each partition its own " <>
                 "directory (MIX_TEST_PARTITION; see \"Tests that write files\" in the " <>
                 "configuration guide)"
    end

    test "no warning with one worker, or without a :tmp_dir test", %{tmp_dir: dir} do
      config = project(dir)
      # With no cache, each run plans its jobs, so the check runs each time.
      FakeHarness.script(tests: tmp_dir_tests())
      assert {:ok, _run} = Engine.run(request(dir, config, %{cache: false}))
      two_workers(%{})
      assert {:ok, _run} = Engine.run(request(dir, config, %{cache: false}))
      assert for({:warning, _} = e <- events(), do: e) == []

      two_workers(%{tests: tmp_dir_tests()})
      assert {:ok, _run} = Engine.run(request(dir, config, %{cache: false}))
      assert [{:warning, %{code: :tmp_dir}}] = for({:warning, _} = e <- events(), do: e)
    end

    test "counts the :tmp_dir tests and names each of their files once", %{tmp_dir: dir} do
      config = project(dir)
      ids = [{DemoTest, :"test a"}, {DemoTest, :"test b"}, {OtherTest, :"test c"}]
      files = ["test/demo_test.exs", "test/demo_test.exs", "test/other_test.exs"]

      tests =
        Map.new(Enum.zip(ids, files), fn {id, file} ->
          {id, %{file: file, excluded?: false, tags: [:tmp_dir]}}
        end)

      two_workers(%{tests: tests, hits: fn _mutant -> Enum.map(ids, &{:test, &1}) end})
      assert {:ok, _run} = Engine.run(request(dir, config, %{cache: false}))

      assert [{:warning, %{message: message}}] = for({:warning, _} = e <- events(), do: e)

      assert [_, named] =
               Regex.run(
                 ~r/\A3 tests the jobs run use @tag :tmp_dir \(in (.*?)\), but the 2 /,
                 message
               )

      assert named |> String.split(", ") |> Enum.sort() ==
               ["test/demo_test.exs", "test/other_test.exs"]
    end

    test "a flaky baseline hints at one worker or a directory per partition", %{tmp_dir: dir} do
      config = project(dir)

      flaky =
        Error.infrastructure("flaky baseline: tests failed, then passed: [...]", %{
          category: "baseline",
          retry: true,
          phase: "baseline"
        })

      two_workers(%{baseline: fn _, _, _ -> {:error, flaky} end})
      assert {:error, %Error{details: %{hint: hint}}} = Engine.run(request(dir, config))
      assert hint == Error.shared_files_hint()

      FakeHarness.script(baseline: fn _, _, _ -> {:error, flaky} end)
      assert {:error, %Error{details: details}} = Engine.run(request(dir, config))
      refute Map.has_key?(details, :hint)

      failing = %{flaky | message: "tests fail with every mutant off: [...]"}
      two_workers(%{baseline: fn _, _, _ -> {:error, failing} end})
      assert {:error, %Error{details: details}} = Engine.run(request(dir, config))
      refute Map.has_key?(details, :hint)
    end
  end
end
