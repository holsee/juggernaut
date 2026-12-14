defmodule Juggernaut.Runner.RetimeTest do
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Runner.Retime

  @a {T, :a}
  @b {T, :b}

  # A run of the mutant on `vm`: a timeout kill resting on `tests`, or (`nil`) any other
  # verdict.
  defp m(vm, tests, cold \\ false), do: {:mutant, %{vm: vm, cold: cold, timed_out: tests}}

  # Runs with no mutant: those that passed (`{vm, tests}` or `{vm, tests, :cold}`), then
  # how they ended.
  defp c(passed, result \\ :passed) do
    passed =
      for run <- passed do
        case run do
          {vm, tests} -> {vm, false, tests}
          {vm, tests, :cold} -> {vm, true, tests}
        end
      end

    {:clean, %{passed: passed, result: result}}
  end

  defp table do
    [
      # Any verdict but a timeout kill stands at once.
      {"a survivor or an assertion kill", [m(0, nil)], :stands},
      {"another verdict after a rerun", [m(0, [@a]), c([{0, [@a]}]), m(0, nil)], :stands},
      # The first timeout: its tests with no mutant, as the control replays them.
      {"a first timeout, warm worker", [m(0, [@a])], {:clean, :kill}},
      {"a first timeout, first job on a fresh VM", [m(0, [@a], true)], {:clean, :kill}},
      {"the tests passed with no mutant", [m(0, [@a]), c([{0, [@a]}])], :mutant},
      # Amendment A: only a test that passed with no mutant on that VM, before, counts.
      {"a timeout again on a test that passed there", [m(0, [@a]), c([{0, [@a]}]), m(0, [@a])],
       :stands},
      {"a timeout on a test that passed there over two runs",
       [m(0, [@a]), c([{0, [@a]}]), m(0, [@b]), c([{0, [@b]}]), m(0, [@a, @b])], :stands},
      {"a timeout again on a test that has not passed there",
       [m(0, [@a]), c([{0, [@a]}]), m(0, [@b])], {:clean, :job}},
      {"that passed on another VM", [m(0, [@a]), c([{1, [@a]}]), m(2, [@a])], {:clean, :job}},
      {"a pass on the VM the mutant left does not count",
       [m(0, [@a]), c([{0, [@a]}]), m(1, [@a])], {:clean, :job}},
      {"a third timeout that no run shows",
       [m(0, [@a]), c([{0, [@a]}]), m(0, [@b]), c([{1, [@a, @b]}]), m(2, [@b])], :unproven},
      # Amendment C: like with like when the mutant runs first on a fresh VM.
      {"fresh against fresh: a real loop",
       [m(0, [@a], true), c([{1, [@a], :cold}]), m(2, [@a], true)], :stands},
      {"fresh mutant, warm run with no mutant",
       [m(0, [@a], true), c([{1, [@a]}]), m(2, [@a], true)], {:clean, :job}},
      {"fresh run with no mutant, warm mutant elsewhere",
       [m(0, [@a]), c([{1, [@a], :cold}]), m(2, [@a])], {:clean, :job}},
      {"fresh against fresh, the test not in that run",
       [m(0, [@b], true), c([{1, [@a], :cold}]), m(2, [@b], true)], {:clean, :job}},
      # Amendment B: how a run with no mutant ends.
      {"one that failed otherwise", [m(0, [@a]), c([], :failed)], :failed},
      # The first that times out may have met a set-up that outlasts the limit, now done (or
      # further on) on that VM: the same runs once more. A second in the job is the end.
      {"a first one that timed out", [m(0, [@a]), c([], :timed_out)], {:clean, :kill}},
      {"a first one that timed out after a pass", [m(0, [@a, @b]), c([{0, [@a]}], :timed_out)],
       {:clean, :kill}},
      {"a first one that timed out on the whole job",
       [m(0, [@a]), c([{0, [@a]}]), m(0, [@b]), c([], :timed_out)], {:clean, :job}},
      {"the same runs then passed", [m(0, [@a]), c([], :timed_out), c([{1, [@a]}])], :mutant},
      {"a loop on the VM where they then passed",
       [m(0, [@a]), c([], :timed_out), c([{1, [@a]}]), m(1, [@a])], :stands},
      {"the same runs failed otherwise", [m(0, [@a]), c([], :timed_out), c([], :failed)],
       :failed},
      {"a second one that timed out", [m(0, [@a]), c([], :timed_out), c([], :timed_out)],
       :unproven},
      {"a second one, on the whole job",
       [m(0, [@a]), c([], :timed_out), c([{0, [@a]}]), m(0, [@b]), c([], :timed_out)], :unproven}
    ]
  end

  test "what a job has seen gives the next step or the verdict" do
    for {name, seen, step} <- table() do
      assert Retime.next(seen) == step, name
    end
  end

  # Random answers to each step it asks for, whatever a worker could give: the next run on
  # the same VM or on a new one, the first job there or not, any tests timing out.
  describe "over 20,000 random histories (seeded)" do
    setup do
      :rand.seed(:exsss, {4, 7, 3})
      {:ok, ends: for(_ <- 1..20_000, do: walk([mutant_run([])]))}
    end

    test "each ends within 6 runs, and every verdict is reached", %{ends: ends} do
      lengths = MapSet.new(ends, fn {_step, seen} -> length(seen) end)
      assert Enum.max(lengths) == 6
      assert MapSet.new(ends, &elem(&1, 0)) == MapSet.new([:stands, :unproven])
    end

    test "a timeout stands only where its tests passed with no mutant", %{ends: ends} do
      kills = for {:stands, seen} <- ends, timeout?(List.last(seen)), do: seen
      assert length(kills) > 1_000
      assert Enum.reject(kills, &shown?/1) == []
    end

    test "a timeout is unproven only where they did not", %{ends: ends} do
      unproven = for {:unproven, seen} <- ends, timeout?(List.last(seen)), do: seen
      assert length(unproven) > 100
      assert Enum.filter(unproven, &shown?/1) == []
    end
  end

  # The steps taken to the end: `{the verdict, the history}`. A control that failed is
  # followed by the mutant on a fresh worker, as the runner's recovery does.
  defp walk(seen) when length(seen) > 20, do: {:no_end, seen}

  defp walk(seen) do
    case Retime.next(seen) do
      step when step in [:mutant, :failed] -> walk(seen ++ [mutant_run(seen)])
      {:clean, _scope} -> walk(seen ++ [clean_run(seen)])
      verdict -> {verdict, seen}
    end
  end

  defp mutant_run(seen) do
    {vm, cold} = any_vm(seen)
    m(vm, Enum.random([[@a], [@a], [@b], [@a, @b], nil]), cold)
  end

  defp clean_run(seen) do
    {vm, cold} = any_vm(seen)
    tests = Enum.random([[@a], [@b], [@a, @b]])

    case Enum.random([:passed, :passed, :timed_out, :failed]) do
      :passed -> {:clean, %{passed: [{vm, cold, tests}], result: :passed}}
      how -> {:clean, %{passed: Enum.random([[], [{vm, cold, tests}]]), result: how}}
    end
  end

  # The VM of the last run known to have one, warm, or a new one.
  defp any_vm(seen) do
    used = Enum.flat_map(seen, &vms/1)
    new = {length(seen), Enum.random([true, false])}
    if used == [], do: new, else: Enum.random([{List.last(used), false}, new])
  end

  defp vms({:mutant, %{vm: vm}}), do: [vm]
  defp vms({:clean, %{passed: passed}}), do: Enum.map(passed, &elem(&1, 0))

  defp timeout?({:mutant, %{timed_out: tests}}), do: tests != nil
  defp timeout?(_clean), do: false

  # Whether what came before shows the last timeout: each of its tests passed with no
  # mutant on that VM, or (amendment C) both ran first on a VM, not the same one.
  defp shown?(seen) do
    {before, [{:mutant, %{vm: vm, cold: cold, timed_out: tests}}]} = Enum.split(seen, -1)
    passed = for {:clean, %{passed: passed}} <- before, run <- passed, do: run
    there = for {^vm, _cold, ran} <- passed, test <- ran, do: test
    fresh = for {other, true, ran} <- passed, other != vm, do: ran

    tests -- there == [] or (cold and Enum.any?(fresh, &(tests -- &1 == [])))
  end
end
