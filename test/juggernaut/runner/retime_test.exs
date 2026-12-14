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
      {"a run with no mutant that timed out", [m(0, [@a]), c([], :timed_out)], :unproven},
      {"one that failed otherwise", [m(0, [@a]), c([], :failed)], :failed},
      {"one that timed out after a pass", [m(0, [@a, @b]), c([{0, [@a]}], :timed_out)], :unproven}
    ]
  end

  test "what a job has seen gives the next step or the verdict" do
    for {name, seen, step} <- table() do
      assert Retime.next(seen) == step, name
    end
  end
end
