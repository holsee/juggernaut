defmodule Juggernaut.RunnerColdTest do
  @moduledoc """
  A timeout kill on a cold worker (HOL-473). The first job on a fresh peer loads the
  project's modules as it calls them, so a test timed by warm runs can pass its limits
  there although the mutant changes nothing. The worker says which job was its peer's
  first (`cold`); a kill that rests only on a timeout in such a run runs once more on
  the worker, now warm, and that verdict stands.

  The scripted worker here models a peer: a recycle, or a run past its deadline or
  whose peer died, gives a fresh peer, whose first job is cold.
  """
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Mutant
  alias Juggernaut.Runner

  @a {T, :"test a"}
  @b {T, :"test b"}
  @inventory %{
    @a => %{file: "test/t_test.exs", line: 3},
    @b => %{file: "test/t_test.exs", line: 7}
  }
  @fp [{"lib/x.ex", X, :f, 1}]
  # A cold run's footprint, told apart from a warm one's.
  @cold_fp [{"lib/x.ex", X, :cold, 0}]

  defp job(opts \\ []) do
    Map.merge(
      %{
        mutant: %Mutant{id: "m", key: "key-m", switch: 4, file: "lib/x.ex", core?: true},
        selection: :tests,
        reason: nil,
        tests: [@a, @b],
        strike: nil,
        cost_ms: 1,
        timeout_ms: 1_000,
        deadline_ms: 2_000
      },
      Map.new(opts)
    )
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

  # Every test of the request passes, but `@a` ends as `a_ends` (when it is not :passed,
  # the run stops there).
  defp ran(request, a_ends) do
    outcomes =
      for id <- Enum.sort(request.only_test_ids),
          do: if(id == @a, do: outcome(id, a_ends), else: outcome(id, :passed))

    failed = Enum.count(outcomes, &(&1.state == :failed))
    %{status: :ok, outcomes: outcomes, counts: %{failed: failed}, drift: []}
  end

  # A worker whose runs `fun.(request, peer)` answers, `peer` holding the boot (from 0)
  # and whether the run is the peer's first (`cold`). Each request is sent to the test
  # as `{:request, switch, cold, timeout_ms}`, each recycle as `{:recycle, reason}`.
  defp worker(fun, opts \\ []) do
    test = self()
    {:ok, peer} = Agent.start_link(fn -> %{boot: 0, fresh: true} end)

    run_job = fn _pid, request, _deadline ->
      %{boot: boot, fresh: cold} = Agent.get(peer, & &1)
      send(test, {:request, request.switch, cold, request.timeout_ms})
      result = fun.(request, %{boot: boot, cold: cold})
      gone? = result.status in [:timeout, :down]
      Agent.update(peer, &%{&1 | boot: &1.boot + if(gone?, do: 1, else: 0), fresh: gone?})

      footprint =
        if request.footprint and result.status == :ok,
          do: %{footprint: if(cold, do: @cold_fp, else: @fp)},
          else: %{}

      {:ok, result |> Map.merge(footprint) |> Map.put(:cold, cold)}
    end

    recycle = fn _pid, reason ->
      send(test, {:recycle, reason})
      Agent.update(peer, &%{&1 | boot: &1.boot + 1, fresh: true})
    end

    [run_job: run_job, recycle: recycle, inventory: @inventory] ++ opts
  end

  # A mutant that changes nothing, on a host where every first run of a fresh peer
  # passes the per-test timeout (`@a`, the first test to call the project).
  defp slow_cold(request, %{cold: cold}),
    do: ran(request, if(cold and request.timeout_ms <= 1_000, do: :timed_out, else: :passed))

  defp run(jobs, opts) do
    outcome = Runner.run(jobs, [{1, :w1}], opts)
    {outcome, requests(), recycles()}
  end

  defp requests do
    receive do
      {:request, switch, cold, timeout_ms} -> [{switch, cold, timeout_ms} | requests()]
    after
      0 -> []
    end
  end

  defp recycles do
    receive do
      {:recycle, reason} -> [reason | recycles()]
    after
      0 -> []
    end
  end

  describe "a timeout kill on the first job of a fresh worker" do
    test "runs again on that worker, now warm; passing there, the mutant survived" do
      {%{results: %{"m" => result}}, requests, recycles} = run([job()], worker(&slow_cold/2))

      assert requests == [{4, true, 1_000}, {4, false, 1_000}]
      assert recycles == []
      assert result.status == :survived
    end

    test "failing an assertion warm, it is killed by that assertion" do
      fun = fn request, %{cold: cold} ->
        ran(request, if(cold, do: :timed_out, else: :failed))
      end

      {%{results: %{"m" => result}}, requests, _recycles} = run([job()], worker(fun))

      assert [{4, true, _}, {4, false, _}] = requests
      assert result.status == :killed and result.kill_kind == :assertion
    end

    test "timing out warm too (a mutant that loops), it is killed by the timeout" do
      fun = fn request, _peer -> ran(request, :timed_out) end
      {%{results: %{"m" => result}}, requests, _recycles} = run([job()], worker(fun))

      assert [{4, true, _}, {4, false, _}] = requests
      assert result.status == :killed and result.kill_kind == :timeout
      assert result.killed_by.id == "test/t_test.exs:3"
    end

    test "on a warm worker is not run again" do
      fun = fn
        %{switch: 1} = request, _peer -> ran(request, :passed)
        request, _peer -> ran(request, :timed_out)
      end

      first = job(mutant: %{job().mutant | id: "w", key: "key-w", switch: 1})
      {%{results: results}, requests, _recycles} = run([first, job()], worker(fun))

      assert [{1, true, _}, {4, false, _}] = requests
      assert results["w"].status == :survived
      assert results["m"].status == :killed and results["m"].kill_kind == :timeout
    end

    test "past its deadline, the recycled worker is warmed by a run with no mutant first" do
      fun = fn
        %{switch: 4}, %{cold: true} -> %{status: :timeout}
        request, _peer -> ran(request, :passed)
      end

      {%{results: %{"m" => result}}, requests, _recycles} = run([job()], worker(fun))

      assert [{4, true, _}, {0, true, _}, {4, false, _}] = requests
      assert result.status == :survived
    end

    test "cold again after the warming run, the kill is never scored: unproven" do
      fun = fn
        _request, %{cold: true} -> %{status: :timeout}
        request, _peer -> ran(request, :passed)
      end

      {%{results: %{"m" => result}}, requests, _recycles} = run([job()], worker(fun))

      assert [{4, true, _}, {0, true, _}, {4, true, _}] = requests
      assert result.status == :unproven and result.origin == :timeout
      assert result.reason =~ "only ever on a cold worker: the job passed its deadline"
    end

    test "cold again by a test's timeout, unproven names the test" do
      fun = fn
        %{switch: 4}, %{boot: 0} -> %{status: :timeout}
        %{switch: 0}, _peer -> %{status: :timeout}
        request, _peer -> ran(request, :timed_out)
      end

      {%{results: %{"m" => result}}, _requests, _recycles} = run([job()], worker(fun))

      assert result.status == :unproven
      assert result.reason =~ "only ever on a cold worker: test/t_test.exs:3 timed out"
    end
  end

  # The two paths of the issue: a release-lane kill whose control recovers on a fresh
  # worker, where the mutant runs again cold; and a reconfirmation, which recycles first.
  # The first worker (boot 0) holds state that fails every test, mutant on or off.
  describe "the paths of HOL-473" do
    defp dirty_first(request, %{boot: 0}), do: ran(request, :failed)
    defp dirty_first(request, peer), do: slow_cold(request, peer)

    test "a control that recovers runs the mutant on a fresh worker: a cold timeout is rerun" do
      {%{results: %{"m" => result}}, requests, recycles} =
        run([job()], worker(&dirty_first/2, control?: true))

      assert [
               "the control failed: " <> _,
               "the control passed on a fresh worker: the mutant runs there again"
             ] = recycles

      assert List.last(requests) == {4, false, 1_000}
      assert result.status == :survived
    end

    test "the same in a run that writes the cache" do
      {%{results: %{"m" => result}, footprints: footprints}, _requests, _recycles} =
        run([job()], worker(&dirty_first/2, control?: true, footprint?: true))

      assert result.status == :survived
      assert footprints == %{"m" => @fp}
    end

    test "a reconfirmation's fresh worker: a cold timeout is rerun" do
      for opts <- [[control?: true], [control?: true, footprint?: true], []] do
        {%{results: %{"m" => result}}, requests, recycles} =
          run([job(fresh?: true, selection: :reconfirm)], worker(&slow_cold/2, opts))

        assert recycles == ["a fresh worker to reconfirm"], inspect(opts)
        assert requests == [{4, true, 1_000}, {4, false, 1_000}], inspect(opts)
        assert result.status == :survived, inspect(opts)
      end
    end
  end

  describe "with the cache written (HOL-188)" do
    # What the cache records is the result `on_result` is given and the outcome's
    # footprint (`Juggernaut.Cache`); neither ever holds the cold kill.
    test "a cold timeout kill is never handed on: only the warm run's verdict is" do
      test = self()
      on_result = fn {result, _job} -> send(test, {:on_result, result.status}) end

      {%{results: %{"m" => result}, footprints: footprints}, requests, _recycles} =
        run([job()], worker(&slow_cold/2, footprint?: true, on_result: on_result))

      assert [{4, true, _}, {4, false, _}] = requests
      assert result.status == :survived
      assert_received {:on_result, :survived}
      refute_received {:on_result, _other}
      assert footprints == %{"m" => @fp}
    end

    test "a mutant that loops is confirmed after its warm run, and keeps its footprint" do
      fun = fn request, _peer -> ran(request, :timed_out) end

      {%{results: %{"m" => result}, footprints: footprints}, requests, _recycles} =
        run([job()], worker(fun, footprint?: true))

      # Cold, warm, then the confirmation with twice the limits.
      assert [{4, true, 1_000}, {4, false, 1_000}, {4, false, 2_000}] = requests
      assert result.status == :killed and result.kill_kind == :timeout
      assert footprints == %{"m" => @fp}
    end

    test "a warm timeout that passes with twice the limits is still unproven" do
      fun = fn request, _peer ->
        ran(request, if(request.timeout_ms <= 1_000, do: :timed_out, else: :passed))
      end

      {%{results: %{"m" => result}, footprints: footprints}, requests, _recycles} =
        run([job()], worker(fun, footprint?: true))

      assert [{4, true, _}, {4, false, _}, {4, false, 2_000}] = requests
      assert result.status == :unproven and result.reason =~ "did not repeat"
      assert footprints == %{}
    end
  end
end
