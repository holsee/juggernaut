defmodule Juggernaut.RunnerFootprintTest do
  @moduledoc "Footprints measured by `Juggernaut.Runner.run/3` (`footprint?: true`)."
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Mutant
  alias Juggernaut.Pool.Worker
  alias Juggernaut.Runner
  alias Juggernaut.Store.Codec

  @a {T, :"test a"}
  @b {T, :"test b"}
  @inventory %{
    @a => %{file: "test/t_test.exs", line: 3},
    @b => %{file: "test/t_test.exs", line: 7}
  }

  defp job(id, opts \\ []) do
    Map.merge(
      %{
        mutant: %Mutant{id: id, key: "key-" <> id, switch: 1, file: "lib/x.ex"},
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

  defp outcome(id, state),
    do: %{
      id: id,
      state: state,
      time_us: 1_000,
      failure: state == :failed && %{kind: :error, exception: ExUnit.AssertionError, message: "x"}
    }

  # Each request is reported; `fun` gives the footprint of a measured request.
  defp opts(fun, extra \\ []) do
    test = self()

    [
      run_job: fn _pid, request, _deadline ->
        send(test, {:measured, request.switch, request.footprint})
        ids = Enum.sort(request.only_test_ids)
        state = if request.switch != 0 and @b in ids, do: :failed, else: :passed
        failed = if state == :failed, do: 1, else: 0

        {:ok,
         %{
           status: :ok,
           outcomes: Enum.map(ids, &outcome(&1, state)),
           counts: %{failed: failed},
           drift: [],
           footprint: if(request.footprint, do: fun.(ids), else: nil)
         }}
      end,
      recycle: fn _pid, _reason -> :ok end,
      inventory: @inventory
    ]
    |> Keyword.merge(extra)
  end

  defp measured do
    receive do
      {:measured, switch, footprint?} -> [{switch, footprint?} | measured()]
    after
      0 -> []
    end
  end

  test "runs with the mutant on are measured, controls are not" do
    outcome =
      Runner.run(
        [job("m")],
        [{1, :w}],
        opts(fn _ids -> [{"lib/x.ex", X, :f, 1}] end, footprint?: true, control?: true)
      )

    assert outcome.footprints == %{"m" => [{"lib/x.ex", X, :f, 1}]}
    assert measured() == [{1, true}, {0, false}]
  end

  test "a strike and the rest are joined" do
    fun = fn ids ->
      if ids == [@a],
        do: [{"lib/x.ex", X, :f, 1}],
        else: [{"lib/x.ex", X, :f, 1}, {"lib/y.ex", Y, :g, 0}]
    end

    outcome = Runner.run([job("m", strike: [@a])], [{1, :w}], opts(fun, footprint?: true))

    assert outcome.footprints == %{"m" => [{"lib/x.ex", X, :f, 1}, {"lib/y.ex", Y, :g, 0}]}
  end

  test "an incomplete run gives no footprint" do
    fun = fn ids -> if ids == [@a], do: :incomplete, else: [{"lib/x.ex", X, :f, 1}] end
    outcome = Runner.run([job("m", strike: [@a])], [{1, :w}], opts(fun, footprint?: true))

    assert outcome.footprints == %{}
  end

  # F6 (HOL-175): a result whose worker died by a signal (the OOM killer, CI, `pkill -9`)
  # is never cached. Its run has no footprint, and `Juggernaut.Cache` records nothing
  # without one, so a false verdict from a dead worker is not reused by a later run.
  test "a worker that dies by a signal with the mutant on gives no footprint" do
    test = self()

    dead = fn _pid, request, _deadline ->
      send(test, {:measured, request.switch, request.footprint})
      {:ok, Worker.lost({:exit, {{:exit_status, 137}, {:gen_server, :call}}})}
    end

    outcome =
      Runner.run(
        [job("m")],
        [{1, :w}],
        opts(fn _ids -> [{"lib/x.ex", X, :f, 1}] end, footprint?: true, run_job: dead)
      )

    assert outcome.footprints == %{}
    assert [{1, true} | _] = measured()
  end

  # Only the dead run goes uncached: the retry on a fresh worker is a whole run, with its
  # own footprint, so a result it settles is cached as any (design notes §10.7).
  test "a retry that settles after one death by a signal is measured and cached" do
    test = self()
    deaths = :counters.new(1, [])
    alive = Keyword.fetch!(opts(fn _ids -> [{"lib/x.ex", X, :f, 1}] end), :run_job)

    once = fn pid, request, deadline ->
      if :counters.get(deaths, 1) == 0 do
        :counters.add(deaths, 1, 1)
        send(test, {:measured, request.switch, request.footprint})
        {:ok, Worker.lost({:exit, {{:exit_status, 137}, {:gen_server, :call}}})}
      else
        alive.(pid, request, deadline)
      end
    end

    outcome =
      Runner.run(
        [job("m")],
        [{1, :w}],
        opts(fn _ids -> [{"lib/x.ex", X, :f, 1}] end, footprint?: true, run_job: once)
      )

    assert %{status: :killed, signals: ["SIGKILL"]} = outcome.results["m"]
    assert outcome.footprints == %{"m" => [{"lib/x.ex", X, :f, 1}]}
    assert [{1, true}, {1, true}] = measured()
  end

  # HOL-188: a kill by ExUnit's per-test timeout can come from a stall the mutant did not
  # cause (a loaded host, a GC pause). Before it is cached, its killing run is made once
  # more with twice the limits: only a kill that times out again keeps its footprint.
  describe "a kill by ExUnit's per-test timeout" do
    defp timeout_outcome(id, true),
      do: %{
        id: id,
        state: :failed,
        time_us: 1_000,
        failure: %{kind: :error, exception: ExUnit.TimeoutError, message: "timed out"}
      }

    defp timeout_outcome(id, false), do: outcome(id, :passed)

    defp timing_out(times_out?) do
      test = self()

      fn _pid, request, deadline ->
        send(test, {:limits, request.switch, request.timeout_ms, deadline, request.footprint})
        ids = Enum.sort(request.only_test_ids)

        timed_out? = request.switch != 0 and @b in ids and times_out?.(request.timeout_ms)

        outcomes = Enum.map(ids, &timeout_outcome(&1, timed_out? and &1 == @b))

        {:ok,
         %{
           status: :ok,
           outcomes: outcomes,
           counts: %{failed: if(timed_out?, do: 1, else: 0)},
           drift: [],
           footprint: if(request.footprint, do: [{"lib/x.ex", X, :f, 1}], else: nil)
         }}
      end
    end

    defp limits do
      receive do
        {:limits, switch, timeout_ms, deadline, footprint?} ->
          [{switch, timeout_ms, deadline, footprint?} | limits()]
      after
        0 -> []
      end
    end

    # Review C-2: evidence that disagrees with itself is unproven, as two deaths by a
    # signal from outside are (scored as not killed when that decides the gate).
    test "is unproven, not cached, when it does not time out again with twice the limits" do
      run_job = timing_out(&(&1 < 2_000))

      outcome =
        Runner.run([job("m")], [{1, :w}], opts(nil, footprint?: true, run_job: run_job))

      assert %{status: :unproven, kill_kind: :timeout, test_lane: nil, reason: reason} =
               outcome.results["m"]

      # Review-0.6.0-c R2-3: the origin, not the kind, is what the verdict reads.
      assert outcome.results["m"].origin == :timeout

      assert reason ==
               "the timeout kill did not repeat: test/t_test.exs:7 timed out, then passed " <>
                 "with twice the limits, so a stall the mutant did not cause may have killed it"

      assert outcome.results["m"].killed_by.file == "test/t_test.exs"
      assert outcome.footprints == %{}

      assert limits() == [
               {1, 1_000, 2_000, true},
               {0, 1_000, 2_000, false},
               {1, 1_000, 2_000, true},
               {1, 2_000, 4_000, false}
             ]
    end

    test "is cached when it times out again" do
      outcome =
        Runner.run(
          [job("m")],
          [{1, :w}],
          opts(nil, footprint?: true, run_job: timing_out(fn _limit -> true end))
        )

      assert %{status: :killed, kill_kind: :timeout} = outcome.results["m"]
      assert outcome.footprints == %{"m" => [{"lib/x.ex", X, :f, 1}]}

      assert limits() == [
               {1, 1_000, 2_000, true},
               {0, 1_000, 2_000, false},
               {1, 1_000, 2_000, true},
               {1, 2_000, 4_000, false}
             ]
    end

    test "confirms the run that timed out, not the strike before it" do
      outcome =
        Runner.run(
          [job("m", strike: [@a])],
          [{1, :w}],
          opts(nil, footprint?: true, run_job: timing_out(fn _limit -> true end))
        )

      assert %{status: :killed, kill_kind: :timeout} = outcome.results["m"]
      assert outcome.footprints == %{"m" => [{"lib/x.ex", X, :f, 1}]}
    end

    test "is confirmed after its control, with the mutant on" do
      outcome =
        Runner.run(
          [job("m")],
          [{1, :w}],
          opts(nil,
            footprint?: true,
            control?: true,
            run_job: timing_out(fn _limit -> true end)
          )
        )

      assert outcome.results["m"].control == :passed
      assert outcome.footprints == %{"m" => [{"lib/x.ex", X, :f, 1}]}

      assert [
               {1, 1_000, 2_000, true},
               {0, _, _, false},
               {1, 1_000, 2_000, true},
               {1, 2_000, 4_000, false}
             ] = limits()
    end

    test "runs no confirmation when the run caches nothing" do
      outcome = Runner.run([job("m")], [{1, :w}], opts(nil, run_job: timing_out(&(&1 < 2_000))))

      assert %{status: :killed, kill_kind: :timeout} = outcome.results["m"]

      assert limits() == [
               {1, 1_000, 2_000, false},
               {0, 1_000, 2_000, false},
               {1, 1_000, 2_000, false}
             ]
    end

    test "stays killed, not cached, when the confirmation kills it another way" do
      calls = :counters.new(1, [])
      timeout = timing_out(fn _limit -> true end)
      assertion = opts(fn _ids -> [] end)[:run_job]

      run_job = fn pid, request, deadline ->
        :counters.add(calls, 1, 1)

        # The kill, its run with no mutant and the mutant again (HOL-473), then this.
        if :counters.get(calls, 1) <= 3,
          do: timeout.(pid, request, deadline),
          else: assertion.(pid, request, deadline)
      end

      outcome =
        Runner.run([job("m")], [{1, :w}], opts(nil, footprint?: true, run_job: run_job))

      assert %{status: :killed, kill_kind: :timeout, reason: "timed out"} = outcome.results["m"]
      assert outcome.footprints == %{}
    end

    test "is unproven when the confirmation gives no verdict, and says what it gave" do
      calls = :counters.new(1, [])
      timeout = timing_out(fn _limit -> true end)

      run_job = fn pid, request, deadline ->
        :counters.add(calls, 1, 1)

        # The kill, its run with no mutant and the mutant again (HOL-473), then this.
        if :counters.get(calls, 1) <= 3,
          do: timeout.(pid, request, deadline),
          else: {:ok, %{status: :harness_error, message: "the tests did not load"}}
      end

      outcome =
        Runner.run([job("m")], [{1, :w}], opts(nil, footprint?: true, run_job: run_job))

      assert %{status: :unproven, reason: "the timeout kill could not be confirmed: " <> rest} =
               outcome.results["m"]

      assert rest == "test/t_test.exs:7 timed out, then the tests did not load"
      assert outcome.results["m"].origin == :timeout
    end

    test "is not cached when the confirmation's worker fails" do
      calls = :counters.new(1, [])
      timeout = timing_out(fn _limit -> true end)

      run_job = fn pid, request, deadline ->
        :counters.add(calls, 1, 1)

        # The kill, its run with no mutant and the mutant again (HOL-473), then this.
        if :counters.get(calls, 1) <= 3,
          do: timeout.(pid, request, deadline),
          else: {:error, Juggernaut.Error.infrastructure("gone", %{})}
      end

      outcome =
        Runner.run([job("m")], [{1, :w}], opts(nil, footprint?: true, run_job: run_job))

      # Review C-8: a confirmation that could not run is said, never silent.
      assert %{status: :unproven, kill_kind: :timeout, reason: reason} = outcome.results["m"]

      assert reason ==
               "the timeout kill could not be confirmed: test/t_test.exs:7 timed out, " <>
                 "then the confirmation's worker failed: gone"

      assert outcome.results["m"].origin == :timeout
      assert outcome.footprints == %{}
    end

    # Review-0.6.0-c R2-3: an unproven result without an origin is read back from the store
    # as one the build left (`Juggernaut.Store.Codec`), which fails the rule `unproven` in a
    # core file instead of making the run incomplete.
    test "no unproven result it builds lacks an origin, and the origin is stored" do
      run_job = timing_out(&(&1 < 2_000))

      outcome =
        Runner.run([job("m")], [{1, :w}], opts(nil, footprint?: true, run_job: run_job))

      unproven = for {_id, %{status: :unproven} = result} <- outcome.results, do: result
      assert [_one] = unproven
      refute Enum.any?(unproven, &is_nil(&1.origin))

      for result <- unproven do
        encoded = result |> Codec.encode() |> Jason.encode!() |> Jason.decode!()
        assert {:ok, %{origin: :timeout}} = Codec.decode(:result, encoded)
      end
    end
  end

  test "every run asks for the run's seed and stops at its first failure" do
    test = self()
    base = opts(fn _ids -> [] end)[:run_job]

    run_job = fn pid, request, deadline ->
      send(test, {:request, request.switch, request.seed, request.max_failures})
      base.(pid, request, deadline)
    end

    Runner.run([job("m")], [{1, :w}], opts(nil, seed: 42, control?: true, run_job: run_job))
    assert_received {:request, 1, 42, 1}
    assert_received {:request, 0, 42, 1}
  end

  test "a result's duration is the time its job took" do
    ticks = :counters.new(1, [])

    clock = fn ->
      :counters.add(ticks, 1, 10)
      1_000 + :counters.get(ticks, 1)
    end

    outcome = Runner.run([job("m")], [{1, :w}], opts(nil, clock: clock))
    duration = outcome.results["m"].duration_ms
    assert duration > 0 and duration < 1_000
  end

  test "nothing is measured unless asked" do
    outcome = Runner.run([job("m")], [{1, :w}], opts(fn _ids -> [] end))

    assert outcome.footprints == %{}
    assert measured() == [{1, false}]
  end
end
