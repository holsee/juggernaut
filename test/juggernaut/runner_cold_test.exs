defmodule Juggernaut.RunnerColdTest do
  @moduledoc """
  A kill that rests only on a timeout (HOL-473). Code that sets itself up on first use
  makes the first run of a test on a VM slower than any later one, and nothing about the
  worker says which tests have paid that cost on its VM (the probe and the baseline split
  the tests between workers, and other mutants' jobs run first). So such a kill runs
  again on a worker where those tests have just passed with no mutant, and the second
  verdict stands (`Juggernaut.Runner.Retime`).

  The scripted worker here models a VM: each first-use set-up is done once per VM and
  kept for its life, and a run past its deadline, one that drifts and a recycle each give
  a fresh VM. Every result names its VM and whether it was the first job there.
  """
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Mutant
  alias Juggernaut.Runner

  @a {T, :"test a"}
  @b {T, :"test b"}
  @c {T, :"test c"}
  @inventory %{
    @a => %{file: "test/t_test.exs", line: 3},
    @b => %{file: "test/t_test.exs", line: 7},
    @c => %{file: "test/t_test.exs", line: 11}
  }
  @fp [{"lib/x.ex", X, :f, 1}]

  defp job(opts \\ []) do
    Map.merge(
      %{
        mutant: %Mutant{id: "m", key: "key-m", switch: 4, file: "lib/x.ex", core?: true},
        selection: :tests,
        reason: nil,
        tests: [@a],
        strike: nil,
        cost_ms: 1,
        timeout_ms: 1_000,
        deadline_ms: 2_000
      },
      Map.new(opts)
    )
  end

  defp other(id, switch, tests, opts \\ []) do
    mutant = %Mutant{id: id, key: "key-" <> id, switch: switch, file: "lib/x.ex"}
    job([mutant: mutant, tests: tests] ++ opts)
  end

  defp outcome(id, :passed), do: %{id: id, state: :passed, time_us: 2_000, failure: nil}
  defp outcome(id, :failed), do: failed(id, ExUnit.AssertionError)
  defp outcome(id, :timed_out), do: failed(id, ExUnit.TimeoutError)

  defp failed(id, exception),
    do: %{
      id: id,
      state: :failed,
      time_us: 3_000,
      failure: %{kind: :error, exception: exception, message: inspect(exception)}
    }

  # A run's result from each test's end, in order, stopping at the first that does not
  # pass (`max_failures: 1`).
  defp ran(ends) do
    {outcomes, _stopped} =
      Enum.reduce(ends, {[], false}, fn
        _end, {outcomes, true} -> {outcomes, true}
        {id, state}, {outcomes, false} -> {outcomes ++ [outcome(id, state)], state != :passed}
      end)

    failed = Enum.count(outcomes, &(&1.state == :failed))
    %{status: :ok, outcomes: outcomes, counts: %{failed: failed}, drift: []}
  end

  # The tests of a request, in order.
  defp tests(request), do: Enum.sort(request.only_test_ids)

  # A project whose tests `needs` each call code that sets itself up on first use (one
  # set-up per key, done once per VM); the mutant changes nothing. A test whose set-up is
  # not done on its VM times out within the normal limits (the set-up is then done), which
  # ends the run, and passes with twice them.
  defp slow(needs) do
    fn request, done ->
      {ends, done} =
        Enum.reduce_while(tests(request), {[], done}, fn test, {ends, done} ->
          key = needs[test]
          ready? = key == nil or key in done or request.timeout_ms > 1_000
          step(ready?, test, ends, MapSet.union(done, MapSet.new(List.wrap(key))))
        end)

      {ran(ends), done}
    end
  end

  defp step(true, test, ends, done), do: {:cont, {ends ++ [{test, :passed}], done}}
  defp step(false, test, ends, done), do: {:halt, {ends ++ [{test, :timed_out}], done}}

  # A worker whose runs `behave.(request, done)` answers (`{result, done}`, `done` the
  # set-ups done on the VM). A result past its deadline or with drift, and a recycle, give
  # a fresh VM. Each request is sent to the test as `{:request, switch, tests, vm, cold,
  # timeout_ms}`, each recycle as `{:recycle, reason}`.
  defp worker(behave, opts \\ []) do
    test = self()
    {:ok, peer} = Agent.start_link(fn -> %{vm: 0, jobs: 0, done: MapSet.new()} end)

    run_job = fn _pid, request, _deadline ->
      %{vm: vm, jobs: jobs, done: done} = Agent.get(peer, & &1)
      cold = jobs == 0
      send(test, {:request, request.switch, tests(request), vm, cold, request.timeout_ms})
      {result, done} = behave.(request, done)
      gone? = result.status in [:timeout, :down] or Map.get(result, :drift, []) != []

      Agent.update(peer, &after_job(&1, gone?, done))

      footprint =
        if request.footprint and result.status == :ok, do: %{footprint: @fp}, else: %{}

      {:ok, result |> Map.merge(footprint) |> Map.merge(%{vm: vm, cold: cold})}
    end

    recycle = fn _pid, reason ->
      send(test, {:recycle, reason})
      Agent.update(peer, &after_job(&1, true, nil))
    end

    [run_job: run_job, recycle: recycle, inventory: @inventory] ++ opts
  end

  defp after_job(peer, true, _done), do: %{vm: peer.vm + 1, jobs: 0, done: MapSet.new()}
  defp after_job(peer, false, done), do: %{peer | jobs: peer.jobs + 1, done: done}

  defp run(jobs, opts) do
    outcome = Runner.run(jobs, [{1, :w1}], opts)
    {outcome, requests(), recycles()}
  end

  defp requests do
    receive do
      {:request, switch, tests, vm, cold, timeout_ms} ->
        [%{switch: switch, tests: tests, vm: vm, cold: cold, timeout_ms: timeout_ms} | requests()]
    after
      0 -> []
    end
  end

  defp switches(requests), do: Enum.map(requests, & &1.switch)

  defp recycles do
    receive do
      {:recycle, reason} -> [reason | recycles()]
    after
      0 -> []
    end
  end

  @lanes [[control?: true], [control?: true, footprint?: true], []]

  describe "a kill that rests only on a timeout runs again where its tests just passed" do
    test "on a worker warm from another job whose tests never ran the set-up (review case 2)" do
      for lane <- @lanes do
        jobs = [other("first", 2, [@b]), job()]
        {%{results: results}, requests, _recycles} = run(jobs, worker(slow(%{@a => :lib}), lane))

        # `first` makes the worker warm without the set-up; `m` times out on it, then its
        # tests pass with no mutant, then it passes on that VM.
        assert switches(requests) == [2, 4, 0, 4], inspect(lane)
        assert Enum.all?(requests, &(&1.vm == 0)), inspect(lane)
        assert results["first"].status == :survived, inspect(lane)
        assert results["m"].status == :survived, inspect(lane)
      end
    end

    test "after a reconfirmation's recycle (review case 2b)" do
      jobs = [other("first", 2, [@b], fresh?: true), job()]

      {%{results: results}, requests, recycles} =
        run(jobs, worker(slow(%{@a => :lib}), control?: true))

      assert recycles == ["a fresh worker to reconfirm"]
      assert switches(requests) == [2, 4, 0, 4]
      assert results["m"].status == :survived
    end

    test "as a worker's first job: the mutant runs again after its control" do
      for lane <- @lanes do
        {%{results: %{"m" => result}}, requests, recycles} =
          run([job()], worker(slow(%{@a => :lib}), lane))

        assert [
                 %{switch: 4, cold: true, vm: 0},
                 %{switch: 0, tests: [@a], vm: 0},
                 %{switch: 4, vm: 0, timeout_ms: 1_000}
               ] = requests

        assert recycles == []
        assert result.status == :survived, inspect(lane)
      end
    end

    test "a mutant that loops times out again there: killed by the timeout" do
      behave = fn
        %{switch: 0} = request, done -> {ran(for t <- tests(request), do: {t, :passed}), done}
        _mutant, done -> {ran([{@a, :timed_out}]), done}
      end

      for lane <- [[control?: true], []] do
        {%{results: %{"m" => result}}, requests, _recycles} = run([job()], worker(behave, lane))

        assert switches(requests) == [4, 0, 4]
        assert %{status: :killed, kill_kind: :timeout, control: :passed} = result
        assert result.killed_by.id == "test/t_test.exs:3"
      end
    end

    test "failing an assertion there, it is killed by that assertion" do
      behave = fn
        %{switch: 0} = request, done ->
          {ran(for t <- tests(request), do: {t, :passed}), done}

        _mutant, done ->
          if :seen in done,
            do: {ran([{@a, :failed}]), done},
            else: {ran([{@a, :timed_out}]), MapSet.put(done, :seen)}
      end

      {%{results: %{"m" => result}}, _requests, _recycles} = run([job()], worker(behave))

      assert result.status == :killed and result.kill_kind == :assertion
    end

    # `@a` alone ran with no mutant, as it ended the first run; `@b` never did.
    test "what the second run rests on is the test that ended it, no other of the job's" do
      second = fn ends ->
        runs = :counters.new(1, [])

        fn
          %{switch: 0} = request, done ->
            {ran(for t <- tests(request), do: {t, :passed}), done}

          _mutant, done ->
            :counters.add(runs, 1, 1)
            {ran(if(:counters.get(runs, 1) == 1, do: [{@a, :timed_out}], else: ends)), done}
        end
      end

      for {ends, kind} <- [
            {[{@a, :timed_out}], :timeout},
            {[{@a, :passed}, {@b, :failed}], :assertion}
          ] do
        {%{results: %{"m" => result}}, requests, _recycles} =
          run([job(tests: [@a, @b])], worker(second.(ends), control?: true))

        assert Enum.map(requests, &{&1.switch, &1.tests}) ==
                 [{4, [@a, @b]}, {0, [@a]}, {4, [@a, @b]}]

        assert result.status == :killed and result.kill_kind == kind
      end
    end

    test "past its deadline: the recycled worker passes the tests with no mutant first" do
      behave = fn
        %{switch: 0} = request, done -> {ran(for t <- tests(request), do: {t, :passed}), done}
        _mutant, done -> {%{status: :timeout}, done}
      end

      {%{results: %{"m" => result}}, requests, _recycles} =
        run([job()], worker(behave, control?: true))

      # The loop passes its deadline on VM 0, the tests pass on VM 1, and it loops there.
      assert [%{switch: 4, vm: 0}, %{switch: 0, vm: 1}, %{switch: 4, vm: 1}] = requests
      assert result.status == :killed and result.kill_kind == :timeout
    end
  end

  describe "what a passed deadline says was still running" do
    # `@a` times out alone, so only `@a` runs with no mutant; then the deadline passes
    # with `@a` still running, `@b` done or not begun.
    test "is what the kill rests on, not every test of the run: it stands" do
      behave = fn
        %{switch: 0} = request, done ->
          {ran(for t <- tests(request), do: {t, :passed}), done}

        _mutant, done ->
          if :timed_out in done,
            do: {%{status: :timeout, running: [@a]}, done},
            else: {ran([{@a, :timed_out}]), MapSet.put(done, :timed_out)}
      end

      {%{results: %{"m" => result}}, requests, _recycles} =
        run([job(tests: [@a, @b])], worker(behave, control?: true))

      assert Enum.map(requests, &{&1.switch, &1.tests}) ==
               [{4, [@a, @b]}, {0, [@a]}, {4, [@a, @b]}]

      assert %{status: :killed, kill_kind: :timeout, control: :passed} = result
    end

    # The same, but `@a` and `@b`, of two async modules, are both running at the deadline.
    test "is every one of several tests: one that passed does not vouch for the other" do
      runs = :counters.new(1, [])

      behave = fn
        %{switch: 0} = request, done ->
          {ran(for t <- tests(request), do: {t, :passed}), done}

        request, done ->
          :counters.add(runs, 1, 1)
          {mutant_run(:counters.get(runs, 1), tests(request)), done}
      end

      {%{results: %{"m" => result}}, requests, _recycles} =
        run([job(tests: [@a, @b])], worker(behave, control?: true))

      assert Enum.map(requests, &{&1.switch, &1.tests}) ==
               [{4, [@a, @b]}, {0, [@a]}, {4, [@a, @b]}, {0, [@a, @b]}, {4, [@a, @b]}]

      assert result.status == :survived
    end

    defp mutant_run(1, _tests), do: ran([{@a, :timed_out}])
    defp mutant_run(2, _tests), do: %{status: :timeout, running: [@a, @b]}
    defp mutant_run(3, tests), do: ran(for t <- tests, do: {t, :passed})

    # The strike, `@a`, passes; the rest, `@b`, passes the deadline. With no mutant `@b`
    # passes second on its VM and drifts, so the mutant never runs where it passed.
    test "with no worker left where it passed, is unproven after three runs of the mutant" do
      behave = fn
        %{switch: 0} = request, done ->
          result = ran(for t <- tests(request), do: {t, :passed})
          drift = if tests(request) == [@b], do: ["processes grew"], else: []
          {%{result | drift: drift}, done}

        request, done ->
          if tests(request) == [@a],
            do: {ran([{@a, :passed}]), done},
            else: {%{status: :timeout, running: [@b]}, done}
      end

      {%{results: %{"m" => result}}, requests, _recycles} =
        run([job(tests: [@a, @b], strike: [@a])], worker(behave, control?: true))

      assert switches(requests) == [4, 4, 0, 0, 4, 4, 0, 0, 4, 4]
      assert result.status == :unproven and result.origin == :timeout

      assert result.reason ==
               "the timeout kill rests on test/t_test.exs:7, which never passed with no " <>
                 "mutant on the worker it timed out on, in three runs of the mutant"
    end

    # As above, with two tests running at each deadline.
    test "names every test it rests on when it is unproven" do
      behave = fn
        %{switch: 0} = request, done ->
          result = ran(for t <- tests(request), do: {t, :passed})
          drift = if tests(request) == [@a], do: [], else: ["processes grew"]
          {%{result | drift: drift}, done}

        request, done ->
          if tests(request) == [@a],
            do: {ran([{@a, :passed}]), done},
            else: {%{status: :timeout, running: [@b, @c]}, done}
      end

      {%{results: %{"m" => result}}, _requests, _recycles} =
        run([job(tests: [@a, @b, @c], strike: [@a])], worker(behave, control?: true))

      assert result.status == :unproven

      assert result.reason =~
               "rests on test/t_test.exs:7, test/t_test.exs:11, which never passed"
    end
  end

  describe "amendment A: the timeout must fall on a test that passed with no mutant there" do
    test "two tests, each with its own set-up: the whole job runs with no mutant, then it" do
      job = job(tests: [@a, @b])

      {%{results: %{"m" => result}}, requests, _recycles} =
        run([job], worker(slow(%{@a => :one, @b => :two}), control?: true))

      assert [
               %{switch: 4, tests: [@a, @b]},
               # The control replays what the kill ran: `@a` alone.
               %{switch: 0, tests: [@a]},
               # Then `@b` meets its own set-up with the mutant on.
               %{switch: 4},
               %{switch: 0, tests: [@a, @b]},
               %{switch: 4}
             ] = requests

      assert result.status == :survived
    end
  end

  describe "amendment B: a run with no mutant that fails" do
    test "by an assertion is a control that failed, as today (exit 3)" do
      behave = fn
        %{switch: 0} = request, done -> {ran(for t <- tests(request), do: {t, :failed}), done}
        _mutant, done -> {ran([{@a, :timed_out}]), done}
      end

      for lane <- [[control?: true], []] do
        {%{results: %{"m" => result}}, _requests, recycles} = run([job()], worker(behave, lane))

        assert ["the control failed: " <> _] = recycles
        assert %{status: :harness_error, control: :failed} = result
        assert result.reason =~ "test fails without the mutant"
      end
    end

    test "by a timeout twice leaves the mutant unproven, never killed" do
      behave = fn
        %{switch: 0}, done -> {%{status: :timeout}, done}
        _mutant, done -> {ran([{@a, :timed_out}]), done}
      end

      {%{results: %{"m" => result}}, requests, _recycles} =
        run([job()], worker(behave, control?: true))

      assert switches(requests) == [4, 0, 0]
      assert result.status == :unproven and result.origin == :timeout
      assert result.control == nil
      assert result.reason =~ "timed out twice with no mutant"
    end
  end

  describe "a set-up that outlasts the test's limit: the run with no mutant goes once more" do
    # The tests with no mutant: `@a` times out until its set-up has had `goes` runs on the
    # VM, each of which finishes one step.
    defp steps(request, done, goes) do
      if Enum.all?(1..goes, &(&1 in done)) do
        {ran(for t <- tests(request), do: {t, :passed}), done}
      else
        next = Enum.find(1..goes, &(&1 not in done))
        {ran([{@a, :timed_out}]), MapSet.put(done, next)}
      end
    end

    # The mutant passes the job's deadline on its first VM, so its tests run on a fresh one.
    defp past_deadline(then_run) do
      fn
        %{switch: 0} = request, done ->
          steps(request, done, 1)

        request, done ->
          if 1 in done, do: then_run.(request, done), else: {%{status: :timeout}, done}
      end
    end

    test "after a passed deadline, a real loop is killed" do
      for lane <- @lanes do
        loops = past_deadline(fn _request, done -> {%{status: :timeout}, done} end)
        {%{results: %{"m" => result}}, requests, _recycles} = run([job()], worker(loops, lane))

        assert [%{switch: 4, vm: 0}, %{switch: 0, vm: 1}, %{switch: 0, vm: 1} | rest] = requests
        assert [%{switch: 4, vm: 1} | _confirmation] = rest

        assert %{status: :killed, kill_kind: :timeout, control: :passed} = result,
               inspect(lane)
      end
    end

    test "after a passed deadline, a survivor survives" do
      for lane <- @lanes do
        changes_nothing = past_deadline(&steps(&1, &2, 1))

        {%{results: %{"m" => result}}, requests, _recycles} =
          run([job()], worker(changes_nothing, lane))

        assert switches(requests) == [4, 0, 0, 4], inspect(lane)
        assert result.status == :survived, inspect(lane)
      end
    end

    test "a set-up that takes two timed-out runs on one worker: a loop dies, a survivor survives" do
      loops = fn
        %{switch: 0} = request, done -> steps(request, done, 2)
        # It meets the set-up first, and loops once that is done.
        request, done -> {ran([{@a, :timed_out}]), elem(steps(request, done, 2), 1)}
      end

      changes_nothing = fn request, done -> steps(request, done, 2) end

      for {behave, status} <- [{loops, :killed}, {changes_nothing, :survived}] do
        {%{results: %{"m" => result}}, requests, _recycles} =
          run([job()], worker(behave, control?: true))

        assert switches(requests) == [4, 0, 0, 4]
        assert Enum.all?(requests, &(&1.vm == 0))
        assert result.status == status
      end
    end

    # The strike, `@a`, passes and the rest, `@b`, loops. With no mutant the strike meets its
    # set-up, so the rest is not run until both are made again.
    test "in the strike, it ends that control, and both of its runs are made again" do
      behave = fn
        %{switch: 0} = request, done ->
          if tests(request) == [@a],
            do: steps(request, done, 1),
            else: {ran([{@b, :passed}]), done}

        request, done ->
          {ran(if(tests(request) == [@a], do: [{@a, :passed}], else: [{@b, :timed_out}])), done}
      end

      {%{results: %{"m" => result}}, requests, _recycles} =
        run([job(tests: [@a, @b], strike: [@a])], worker(behave, control?: true))

      assert Enum.map(requests, &{&1.switch, &1.tests}) ==
               [{4, [@a]}, {4, [@b]}, {0, [@a]}, {0, [@a]}, {0, [@b]}, {4, [@a]}, {4, [@b]}]

      assert %{status: :killed, kill_kind: :timeout, control: :passed} = result
    end

    test "a loop whose process drifts leaves a fresh worker each time: killed" do
      behave = fn
        %{switch: 0} = request, done ->
          steps(request, done, 1)

        _mutant, done ->
          {Map.put(ran([{@a, :timed_out}]), :drift, ["processes grew"]), done}
      end

      {%{results: %{"m" => result}}, requests, _recycles} =
        run([job()], worker(behave, control?: true))

      assert Enum.map(requests, &{&1.switch, &1.vm}) == [{4, 0}, {0, 1}, {0, 1}, {4, 1}]
      assert result.status == :killed and result.kill_kind == :timeout
    end
  end

  describe "amendment C: a job that drifts after every run, so no VM stays warm" do
    defp drifting(behave) do
      fn request, done ->
        {result, done} = behave.(request, done)
        {Map.put(result, :drift, ["processes grew"]), done}
      end
    end

    test "a real loop: the mutant, first on a fresh VM, times out where a fresh run passed" do
      behave =
        drifting(fn
          %{switch: 0} = request, done -> {ran(for t <- tests(request), do: {t, :passed}), done}
          _mutant, done -> {ran([{@a, :timed_out}]), done}
        end)

      {%{results: %{"m" => result}}, requests, _recycles} =
        run([job()], worker(behave, control?: true))

      assert [
               %{switch: 4, vm: 0, cold: true},
               %{switch: 0, vm: 1, cold: true},
               %{switch: 4, vm: 2, cold: true}
             ] = requests

      assert result.status == :killed and result.kill_kind == :timeout
    end

    test "a slow set-up: each fresh run with no mutant times out too, so it is unproven" do
      {%{results: %{"m" => result}}, requests, _recycles} =
        run([job()], worker(drifting(slow(%{@a => :lib})), control?: true))

      assert switches(requests) == [4, 0, 0]
      assert result.status == :unproven and result.origin == :timeout
    end
  end

  describe "a timeout on a worker the runner recycled itself" do
    # The job's first `n` runs end as `result`, the later ones as `later` answers.
    defp first(n, result, later) do
      calls = :counters.new(1, [])

      fn request, done ->
        :counters.add(calls, 1, 1)
        if :counters.get(calls, 1) <= n, do: {result, done}, else: later.(request, done)
      end
    end

    defp loops do
      fn
        %{switch: 0} = request, done -> {ran(for t <- tests(request), do: {t, :passed}), done}
        _mutant, done -> {ran([{@a, :timed_out}]), done}
      end
    end

    defp switch_and_vm(requests), do: Enum.map(requests, &{&1.switch, &1.vm})

    # It survives on a worker with an earlier job's state, so it runs again on a fresh one,
    # where it times out: in the set-up, or looping.
    test "after a survivor's rerun on a fresh worker: it runs again where its tests passed" do
      survived = Map.put(ran([{@a, :passed}]), :residue, ["left state"])

      for {later, status} <- [{slow(%{@a => :lib}), :survived}, {loops(), :killed}] do
        {%{results: %{"m" => result}}, requests, recycles} =
          run([job()], worker(first(1, survived, later), control?: true))

        assert recycles == ["a survivor on a worker holding earlier jobs' state: left state"]
        assert switch_and_vm(requests) == [{4, 0}, {4, 1}, {0, 1}, {4, 1}]
        assert result.status == status
      end
    end

    # Its kill and its control both fail on the first worker; the control passes on a fresh
    # one (with the set-up, once warm), and the mutant times out on another.
    test "after a control that recovered: it runs again where its tests passed" do
      failed = ran([{@a, :failed}])

      for {later, status, control_runs} <- [
            {slow(%{@a => :lib}), :survived, [{0, 1}, {0, 1}]},
            {loops(), :killed, [{0, 1}]}
          ] do
        {%{results: %{"m" => result}}, requests, recycles} =
          run([job()], worker(first(2, failed, later), control?: true))

        assert ["the control failed: " <> _, "the control passed on a fresh worker: " <> _] =
                 recycles

        assert switch_and_vm(requests) ==
                 [{4, 0}, {0, 0}] ++ control_runs ++ [{4, 2}, {0, 2}, {4, 2}]

        assert result.status == status
        assert result.control == if(status == :killed, do: :recovered)
      end
    end

    # The run with no mutant fails on the first worker and passes on a fresh one. The mutant
    # times out again on another, so its tests run there with no mutant before it counts: all
    # of the job's, as after any second timeout. After a first one only `@a`, which ended it.
    test "after the run with no mutant recovered: what was seen before it still counts" do
      calls = :counters.new(1, [])

      behave = fn request, done ->
        :counters.add(calls, 1, 1)

        if :counters.get(calls, 1) == 2,
          do: {ran([{@a, :failed}]), done},
          else: loops().(request, done)
      end

      {%{results: %{"m" => result}}, requests, recycles} =
        run([job(tests: [@a, @b])], worker(behave, control?: true))

      assert ["the control failed: " <> _, "the control passed on a fresh worker: " <> _] =
               recycles

      assert switch_and_vm(requests) == [{4, 0}, {0, 0}, {0, 1}, {4, 2}, {0, 2}, {4, 2}]
      assert [_, %{tests: [@a]}, %{tests: [@a]}, _, %{tests: [@a, @b]}, _] = requests
      assert %{status: :killed, kill_kind: :timeout, control: :recovered} = result
    end
  end

  describe "with the cache written (HOL-188)" do
    test "the kill is never handed on before its tests pass with no mutant: only the verdict" do
      test = self()
      on_result = fn {result, _job} -> send(test, {:on_result, result.status}) end

      {%{results: %{"m" => result}, footprints: footprints}, _requests, _recycles} =
        run(
          [job()],
          worker(slow(%{@a => :lib}), control?: true, footprint?: true, on_result: on_result)
        )

      assert result.status == :survived
      assert_received {:on_result, :survived}
      refute_received {:on_result, _other}
      assert footprints == %{"m" => @fp}
    end

    test "a mutant that loops is confirmed after its second run, and keeps its footprint" do
      behave = fn
        %{switch: 0} = request, done -> {ran(for t <- tests(request), do: {t, :passed}), done}
        _mutant, done -> {ran([{@a, :timed_out}]), done}
      end

      {%{results: %{"m" => result}, footprints: footprints}, requests, _recycles} =
        run([job()], worker(behave, control?: true, footprint?: true))

      assert [%{switch: 4}, %{switch: 0}, %{switch: 4}, %{switch: 4, timeout_ms: 2_000}] =
               requests

      assert result.status == :killed and result.kill_kind == :timeout
      assert footprints == %{"m" => @fp}
    end

    test "a timeout that repeats but passes with twice the limits is still unproven" do
      behave = fn
        %{switch: 0} = request, done -> {ran(for t <- tests(request), do: {t, :passed}), done}
        %{timeout_ms: 1_000}, done -> {ran([{@a, :timed_out}]), done}
        _confirmation, done -> {ran([{@a, :passed}]), done}
      end

      {%{results: %{"m" => result}, footprints: footprints}, _requests, _recycles} =
        run([job()], worker(behave, control?: true, footprint?: true))

      assert result.status == :unproven and result.reason =~ "did not repeat"
      assert footprints == %{}
    end
  end

  describe "the boot lane" do
    # Each boot-lane run is the first job on a fresh VM, so the mutant's boot and its
    # control's boot compare like with like.
    defp boot_ran(ends), do: ran(ends) |> Map.put(:runs, [Enum.map(ends, &elem(&1, 0))])

    # Runs `job` in the boot lane: its mutant's run ends as `mutant`, a run with no mutant
    # as `control`. Gives the result and what each run with no mutant replayed (`nil` for
    # the slot's control).
    defp boot(job, mutant, control, control?) do
      test = self()

      boot_run = fn
        0, opts ->
          send(test, {:control, opts[:replay]})
          {:ran, control}

        _mutant, _opts ->
          {:ran, mutant}
      end

      unused = worker(fn _request, done -> {ran([]), done} end)
      opts = [control?: control?, boot_run: boot_run] ++ unused
      %{results: %{"m" => result}} = Runner.run([job], [{:boot, 1}], opts)
      {result, controls()}
    end

    defp controls do
      receive do
        {:control, replay} -> [replay | controls()]
      after
        0 -> []
      end
    end

    # Its strike kills, so the gate's slot control does not cover it: its own does.
    defp struck, do: job(selection: :boot, boot: [tests: [@a, @b], strike: [@a]])
    # It ran the whole suite, as its slot's control does.
    defp whole, do: job(selection: :boot, boot: [tests: [@a]])

    @timed_out [{@a, :timed_out}]
    @own [[[@a]]]
    @slot [nil]

    # In the gate and release lanes (true) and in the inner lane, which controls nothing else.
    @lanes_and_controls [{:struck, true, @own}, {:struck, false, @own}] ++
                          [{:whole, true, @slot}, {:whole, false, @own}]

    defp boot_job(:struck), do: struck()
    defp boot_job(:whole), do: whole()

    test "a timeout kill stands when its control passed the test on a fresh boot" do
      for {kind, control?, controls} = case <- @lanes_and_controls do
        {result, ran} =
          boot(boot_job(kind), boot_ran(@timed_out), boot_ran([{@a, :passed}]), control?)

        assert ran == controls, inspect(case)

        assert %{status: :killed, kill_kind: :timeout, control: :passed} = result,
               inspect(case)
      end
    end

    test "a control that times out on its fresh boot too leaves it unproven" do
      for {kind, control?, _controls} = case <- @lanes_and_controls do
        {result, _ran} =
          boot(boot_job(kind), boot_ran(@timed_out), boot_ran(@timed_out), control?)

        assert %{status: :unproven, origin: :timeout} = result, inspect(case)
        assert result.reason =~ "timed out", inspect(case)
        assert result.reason =~ "with no mutant too", inspect(case)
      end
    end

    test "a control that fails otherwise is a harness error, as today" do
      for {kind, control?, _controls} = case <- @lanes_and_controls do
        {result, _ran} =
          boot(boot_job(kind), boot_ran(@timed_out), boot_ran([{@a, :failed}]), control?)

        assert %{status: :harness_error, control: :failed} = result, inspect(case)
      end
    end

    test "a control that passed without the test the kill rests on leaves it unproven" do
      {result, _ran} =
        boot(struck(), boot_ran(@timed_out), boot_ran([{@b, :passed}]), true)

      assert %{status: :unproven, origin: :timeout} = result
      assert result.reason =~ "did not run in its control"
    end

    # The strike passed and the rest, `@a`, passed the deadline, with nobody to say what was
    # still running; the control ran the strike alone.
    test "a passed deadline rests on every test of the run that passed it" do
      mutant = %{status: :timeout, runs: [[@b], [@a]]}
      {result, _ran} = boot(struck(), mutant, boot_ran([{@b, :passed}]), true)
      assert %{status: :unproven, origin: :timeout} = result
      assert result.reason =~ "did not run in its control"

      {result, _ran} = boot(struck(), mutant, boot_ran([{@b, :passed}, {@a, :passed}]), true)
      assert %{status: :killed, kill_kind: :timeout, control: :passed} = result
    end

    test "any other kill is a harness error when its control times out, as today" do
      for job <- [struck(), whole()] do
        {result, _ran} = boot(job, boot_ran([{@a, :failed}]), boot_ran(@timed_out), true)
        assert %{status: :harness_error, control: :failed} = result
      end
    end
  end
end
