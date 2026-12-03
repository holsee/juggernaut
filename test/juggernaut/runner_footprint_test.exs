defmodule Juggernaut.RunnerFootprintTest do
  @moduledoc "Footprints measured by `Juggernaut.Runner.run/3` (`footprint?: true`)."
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Mutant
  alias Juggernaut.Pool.Worker
  alias Juggernaut.Runner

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

  test "nothing is measured unless asked" do
    outcome = Runner.run([job("m")], [{1, :w}], opts(fn _ids -> [] end))

    assert outcome.footprints == %{}
    assert measured() == [{1, false}]
  end
end
