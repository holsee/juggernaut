defmodule Juggernaut.Runner.BootLaneTest do
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Config
  alias Juggernaut.Error
  alias Juggernaut.Pool.Worker
  alias Juggernaut.Runner.BootLane
  alias Juggernaut.Runner.Schedule

  defp lost(reason), do: Worker.boot_error(:boot, {:call, reason}, "")

  defp config(connections \\ []) do
    connections = Keyword.merge([budget: :none, per_worker: :auto], connections)
    struct(Config, workers: :auto, worker_schedulers: 2, connections: connections)
  end

  describe "concurrency/2" do
    test "with no budget and the pool stopped, as many as the pool had" do
      assert {8, reason} = BootLane.concurrency(config(), %{jobs: 430, pool: 8, live: 0})

      assert reason ==
               "8 at once (430 mutants, a pool of 8): no connection budget is set, so as " <>
                 "many as the pool's workers, whose connections the pool's boot held at once"
    end

    test "never more than the jobs, never fewer than one" do
      assert {3, _} = BootLane.concurrency(config(), %{jobs: 3, pool: 8, live: 0})

      assert {1, "1 at once (1 mutant, a pool of 8): " <> _} =
               BootLane.concurrency(config(), %{jobs: 1, pool: 8, live: 0})
    end

    test "with no budget and live pool workers (the server), one at a time" do
      assert {1, reason} = BootLane.concurrency(config(), %{jobs: 40, pool: 8, live: 8})
      assert reason =~ "8 pool workers stay up and no connection budget is set, so one at a time"
      assert reason =~ "set connections: [budget: N]"
    end

    test "a budget gives what the live workers leave of it, counting every peer the same" do
      # per_worker :auto is twice worker_schedulers (2): 4 connections a peer.
      assert {5, reason} =
               BootLane.concurrency(config(budget: 20), %{jobs: 40, pool: 8, live: 0})

      assert reason =~ "a budget of 20 connections at 4 per worker"

      assert {2, reason} =
               BootLane.concurrency(config(budget: 40), %{jobs: 40, pool: 8, live: 8})

      assert reason =~ ", less 8 live pool workers"

      # The server's pool keeps one peer's room (Engine.pool_options/2): 7 live of 8 fit.
      assert {1, reason} =
               BootLane.concurrency(config(budget: 32, per_worker: 4), %{
                 jobs: 9,
                 pool: 7,
                 live: 7
               })

      assert reason =~ ", less 7 live pool workers"
      refute reason =~ "no room"

      assert {8, reason} =
               BootLane.concurrency(config(budget: 400), %{jobs: 40, pool: 8, live: 0})

      refute reason =~ "no room"
    end

    test "a budget the live workers fill gives no boot worker, never one over it" do
      assert {0, reason} =
               BootLane.concurrency(config(budget: 32, per_worker: 4), %{
                 jobs: 9,
                 pool: 8,
                 live: 8
               })

      assert reason ==
               "0 at once (9 mutants, a pool of 8): a budget of 32 connections at 4 per " <>
                 "worker, less 8 live pool workers leaves no room for a boot worker, so the " <>
                 "boot lane does not run (a budget of 36 gives it one: 9 peers at 4)"
    end
  end

  describe "staged/3" do
    @a {T, :"test a"}
    @b {T, :"test b"}
    @c {T, :"test c"}

    defp outcome(id, :failed),
      do: %{
        id: id,
        state: :failed,
        time_us: 1000,
        failure: %{kind: :error, exception: ExUnit.AssertionError, message: "no"}
      }

    defp outcome(id, state), do: %{id: id, state: state, time_us: 1000}

    defp result(outcomes) do
      failed = Enum.count(outcomes, &(&1.state == :failed))
      counts = %{run: length(outcomes), failed: failed, excluded: 0, skipped: 0}
      %{status: :ok, outcomes: outcomes, counts: counts}
    end

    # A run function that reports each call's tests and answers from `answers` by them.
    defp runs(answers) do
      test = self()

      fn job ->
        tests = job.only_test_ids |> MapSet.to_list() |> Enum.sort()
        send(test, {:ran, tests, job.switch})
        Map.fetch!(answers, tests)
      end
    end

    defp passing(ids), do: {:ok, result(Enum.map(ids, &outcome(&1, :passed)))}

    defp calls do
      receive do
        {:ran, tests, _switch} -> [tests | calls()]
      after
        0 -> []
      end
    end

    @job %{switch: 7, seed: 0, timeout_ms: 100, max_failures: 1}

    # The runs of a suite with no integration test: a strike, then the rest.
    defp strike_then_rest(run, job, tests, strike),
      do: BootLane.staged(run, job, Schedule.stages(tests, [], strike))

    test "no strike, or a strike that is the whole suite, runs the suite once" do
      whole = {:ok, result([outcome(@a, :passed), outcome(@b, :passed)])}
      run = runs(%{[@a, @b] => whole})

      assert {:ran, %{counts: %{run: 2}, runs: [[@a, @b]]}} =
               strike_then_rest(run, @job, [@a, @b], [])

      assert {:ran, %{runs: [[@a, @b]]}} =
               strike_then_rest(run, @job, [@a, @b], [@b, @a, @c])

      assert calls() == [[@a, @b], [@a, @b]]
    end

    test "a strike that kills is the outcome, and the rest never runs" do
      killed = {:ok, result([outcome(@b, :failed)])}
      run = runs(%{[@b] => killed})

      assert {:ran, %{outcomes: [%{id: @b, state: :failed}], runs: [[@b]]}} =
               strike_then_rest(run, @job, [@a, @b, @c], [@b])

      assert calls() == [[@b]]
    end

    test "a strike that passes runs the rest, the strike's outcomes and counts in front" do
      rest = {:ok, result([outcome(@a, :passed), outcome(@c, :failed)])}
      run = runs(%{[@b] => {:ok, result([outcome(@b, :passed)])}, [@a, @c] => rest})

      assert {:ran, joined} = strike_then_rest(run, @job, [@a, @b, @c], [@b])
      assert Enum.map(joined.outcomes, & &1.id) == [@b, @a, @c]
      assert joined.counts == %{run: 3, failed: 1, excluded: 0, skipped: 0}
      assert joined.runs == [[@b], [@a, @c]]
      assert calls() == [[@b], [@a, @c]]
    end

    test "a strike or a rest that gives no verdict is the outcome as it came" do
      lost = %{status: :harness_error, message: "lost", outcomes: [], counts: nil}
      error = {:error, Error.infrastructure("worker boot failed")}
      passed = {:ok, result([outcome(@b, :passed)])}

      run = runs(%{[@b] => {:ok, lost}})
      assert {:ran, strike_lost} = strike_then_rest(run, @job, [@a, @b], [@b])
      assert strike_lost == Map.put(lost, :runs, [[@b]])
      assert calls() == [[@b]]

      run = runs(%{[@b] => error})
      assert ^error = strike_then_rest(run, @job, [@a, @b], [@b])

      run = runs(%{[@b] => passed, [@a] => {:ok, lost}})
      assert {:ran, rest_lost} = strike_then_rest(run, @job, [@a, @b], [@b])
      assert rest_lost == Map.put(lost, :runs, [[@b], [@a]])

      run = runs(%{[@b] => passed, [@a] => error})
      assert ^error = strike_then_rest(run, @job, [@a, @b], [@b])
    end

    test "the rest's test files failing to load is a boot kill" do
      passed = {:ok, result([outcome(@b, :passed)])}
      run = runs(%{[@b] => passed, [@a] => {:load_error, "failed to load"}})
      assert strike_then_rest(run, @job, [@a, @b], [@b]) == {:killed, :boot, "failed to load"}
    end

    test "integration tests run only once the unit tests have all passed, each lane struck apart" do
      # @a is a unit test, @b and @c integration tests; the strike holds one of each lane.
      stages = Schedule.stages([@a, @b, @c], [@b, @c], [@a, @c])
      assert stages == [[@a], [@c], [@b]]

      run = runs(%{[@a] => passing([@a]), [@c] => passing([@c]), [@b] => passing([@b])})
      assert {:ran, all} = BootLane.staged(run, @job, stages)
      assert Enum.map(all.outcomes, & &1.id) == [@a, @c, @b]
      assert all.counts.run == 3 and all.runs == stages
      assert calls() == [[@a], [@c], [@b]]

      killed = {:ok, result([outcome(@a, :failed)])}
      assert {:ran, %{runs: [[@a]]}} = BootLane.staged(runs(%{[@a] => killed}), @job, stages)
      assert calls() == [[@a]]
    end
  end

  describe "replay/3" do
    @control %{switch: 0, seed: 7, timeout_ms: 100, max_failures: 1}

    test "makes the runs again in order, with the job's switch and seed, and passes when all do" do
      test = self()

      run = fn job ->
        send(test, {:replayed, job.only_test_ids |> MapSet.to_list() |> Enum.sort(), job})
        passing(MapSet.to_list(job.only_test_ids))
      end

      assert {:ran, last} = BootLane.replay(run, @control, [[@b], [@a, @c]])
      assert Enum.map(last.outcomes, & &1.state) == [:passed, :passed]
      assert_received {:replayed, [@b], %{switch: 0, seed: 7}}
      assert_received {:replayed, [@a, @c], %{switch: 0, seed: 7}}
    end

    test "stops at the first run that fails: a test that fails first on a fresh boot" do
      # @b passes after @a has run, but fails when the strike runs it first on a fresh boot.
      run = runs(%{[@b] => {:ok, result([outcome(@b, :failed)])}, [@a, @c] => passing([@a, @c])})

      assert {:ran, %{outcomes: [%{id: @b, state: :failed}]}} =
               BootLane.replay(run, @control, [[@b], [@a, @c]])

      assert calls() == [[@b]]
    end

    test "a run that gives no verdict is the outcome as it came" do
      error = {:error, Error.infrastructure("worker boot failed")}
      lost = %{status: :timeout, outcomes: [], counts: nil}

      assert ^error = BootLane.replay(runs(%{[@b] => error}), @control, [[@b], [@a]])

      assert {:ran, %{status: :timeout}} =
               BootLane.replay(runs(%{[@b] => passing([@b]), [@a] => {:ok, lost}}), @control, [
                 [@b],
                 [@a]
               ])
    end
  end

  describe "lane_runs?/2" do
    test "a kill in the suite's unit or integration lane is covered by the lane's control" do
      opts = [tests: [@a, @b, @c], integration: [@c], strike: [@b]]
      assert BootLane.lane_runs?([[@a, @b]], opts)
      assert BootLane.lane_runs?([[@a, @b], [@c]], opts)
      refute BootLane.lane_runs?([[@b]], opts)
      refute BootLane.lane_runs?([[@b], [@a]], opts)
      refute BootLane.lane_runs?([[@c]], opts)

      assert BootLane.lane_runs?([[@a, @b, @c]], tests: [@a, @b, @c])
      refute BootLane.lane_runs?([[@a, @b]], tests: [@a, @b, @c])
    end
  end

  describe "lazy_files/2" do
    @files %{@a => "test/a_test.exs", @b => "test/b_test.exs", @c => "test/a_test.exs"}

    test "a job of more than one run loads its first run's files at boot, sorted" do
      opts = [tests: [@a, @b, @c], strike: [@c, @b], files: @files]
      assert BootLane.lazy_files([@c, @b], opts) == ["test/a_test.exs", "test/b_test.exs"]
      assert BootLane.lazy_files([@b], opts) == ["test/b_test.exs"]

      unit_then_integration = [tests: [@a, @b, @c], integration: [@b], files: @files]
      assert BootLane.lazy_files([@a, @c], unit_then_integration) == ["test/a_test.exs"]
    end

    test "a replay loads its first run's files, as the kill it replays did" do
      opts = [tests: [@a, @b, @c], replay: [[@b]], files: @files]
      assert BootLane.lazy_files([@b], opts) == ["test/b_test.exs"]
    end

    test "a job of one run, or one with no files, loads every file" do
      assert BootLane.lazy_files([@a, @b, @c], tests: [@a, @b, @c], files: @files) == nil
      assert BootLane.lazy_files([@b], tests: [@a, @b, @c], strike: [@b]) == nil
    end
  end

  describe "limits/2" do
    test "a run of integration tests only has the integration lane's timeouts" do
      opts = [tests: [@a, @b, @c], integration: [@c], timeout_ms: 10, deadline_ms: 30]
      lanes = Keyword.put(opts, :integration_timeouts, {50, 90})

      assert BootLane.limits(lanes, MapSet.new([@c])) == {50, 90}
      assert BootLane.limits(lanes, MapSet.new([@a, @c])) == {10, 30}
      assert BootLane.limits(lanes, [@a]) == {10, 30}
      assert BootLane.limits(opts, [@c]) == {10, 30}
      assert BootLane.limits([tests: [@a, @b]], [@a]) == {60_000, 120_000}
    end
  end

  describe "boot_failure/2" do
    test "the app or the tests failing to load with the switch on is a boot kill" do
      for stage <- [:start, :tests], switched? <- [true, false] do
        error = Worker.boot_error(:boot, %{stage: stage, message: "no"}, "")
        assert BootLane.boot_failure(error, switched?) == {:killed, :boot, error.message}
      end
    end

    test "a peer that dies with the switch on is a crash kill" do
      error = lost({:exit, {:exit_status, 1}})
      assert BootLane.boot_failure(error, true) == {:killed, :crash, error.message}
    end

    test "a peer that dies by a signal with the switch on says which, for a retry" do
      error = lost({:exit, {{:exit_status, 137}, {:peer, :call, []}}})
      assert error.details.signal == "SIGKILL"
      assert BootLane.boot_failure(error, true) == {:died, "SIGKILL", error.message}
      # Before the switch is on it is still nothing to do with the mutant.
      assert BootLane.boot_failure(error, false) == {:error, error}
    end

    test "a peer that hangs past the boot timeout with the switch on is a timeout kill" do
      error = lost({:exit, {:timeout, {:peer, :call, []}}})
      assert BootLane.boot_failure(error, true) == {:killed, :timeout, error.message}
    end

    test "a peer lost before the switch is on is an infrastructure error" do
      for reason <- [{:exit, :noconnection}, {:exit, {:timeout, {:peer, :call, []}}}] do
        error = lost(reason)
        assert BootLane.boot_failure(error, false) == {:error, error}
      end
    end

    test "a failure before the switch, or a peer that never started, is infrastructure" do
      for reason <- [%{stage: :project, message: "x"}, %{stage: :setup, message: "y"}] do
        error = Worker.boot_error(:boot, reason, "")
        assert {:error, %Error{type: :infrastructure}} = BootLane.boot_failure(error, true)
      end

      unstarted = Worker.boot_error(:boot, {:start, :enoent}, "")
      assert BootLane.boot_failure(unstarted, true) == {:error, unstarted}
    end
  end

  describe "run/2 on a fake VM (HOL-166)" do
    @describetag :tmp

    @test_ref {BootLaneSample, :"test passes"}
    @clocks %{load: 3}

    # A fake VM for the boot worker: its boot writes the progress file it is given, as a
    # real boot does, and its one run gives `outcomes`. The test hears each resume.
    defp lane_vm(outcomes) do
      test = self()

      fn
        {:start, _peer_opts} ->
          :ok

        # A fresh worker is given the mutant in its boot options, a held one at its reboot.
        {Juggernaut.Peer.Boot, :park, [opts]} ->
          switched(test, :parked, opts)
          {:ok, %{parked_ms: 1}}

        {Juggernaut.Peer.Boot, :resume, [overrides]} ->
          switched(test, :resumed, overrides)
          {:ok, %{env: %{}, databases: [], clocks: @clocks}}

        {Juggernaut.Peer.Runner, :run_job, [_job]} ->
          %{status: :ok, outcomes: outcomes, counts: %{failed: 0}, drift: []}
      end
    end

    defp switched(test, stage, %{progress: progress} = opts) do
      send(test, {stage, Map.take(opts, [:switch, :progress, :test_files, :extra])})
      File.write!(progress, "switched")
    end

    defp switched(_test, _stage, _opts), do: :ok

    defp lane_opts(dir, outcomes),
      do: [
        tests: [@test_ref],
        worker: [sandbox: dir, vm: {Juggernaut.FakeVm, lane_vm(outcomes)}]
      ]

    test "a fresh boot runs the suite with the mutant on, then removes its progress file",
         %{tmp_dir: dir} do
      passed = [%{id: "t", state: :passed}]
      assert {:ran, result} = BootLane.run(7, lane_opts(dir, passed))
      assert result.boot_ms == @clocks
      assert result.runs == [[@test_ref]]
      assert result.outcomes == passed

      assert_received {:parked, %{switch: 7, progress: progress, test_files: nil}}
      assert String.starts_with?(progress, System.tmp_dir!())
      refute File.exists?(progress)
    end

    test "a replay loads only its first run's files, with the worker's own boot options",
         %{tmp_dir: dir} do
      files = %{@test_ref => "test/sample_test.exs"}
      opts = lane_opts(dir, [%{id: "t", state: :passed}])
      opts = Keyword.update!(opts, :worker, &Keyword.put(&1, :boot, %{extra: :kept}))
      opts = opts ++ [replay: [[@test_ref]], files: files]

      assert {:ran, _result} = BootLane.run(4, opts)

      assert_received {:parked, %{switch: 4, test_files: ["test/sample_test.exs"], extra: :kept}}

      held = BootLane.start_held([1], opts)

      try do
        assert {:ran, _result} = BootLane.run(5, Keyword.put(opts, :held, held))
        assert_receive {:resumed, %{switch: 5, test_files: ["test/sample_test.exs"]}}, 5_000
      after
        BootLane.stop_held(held)
      end
    end

    test "a held worker reboots with the mutant, and its progress file goes too",
         %{tmp_dir: dir} do
      opts = lane_opts(dir, [%{id: "t", state: :passed}])
      held = BootLane.start_held([1], opts)

      try do
        assert {:ran, result} = BootLane.run(9, Keyword.put(opts, :held, held))
        assert result.runs == [[@test_ref]]
        assert_receive {:resumed, %{switch: 9, progress: progress, test_files: nil}}, 5_000
        refute File.exists?(progress)
      after
        BootLane.stop_held(held)
      end
    end
  end
end
