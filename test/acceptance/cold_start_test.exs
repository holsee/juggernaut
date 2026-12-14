defmodule Juggernaut.Acceptance.ColdStartTest do
  @moduledoc """
  Code that sets itself up on first use, in steps (HOL-473): `PlainLib.Slow` takes two
  steps of 250 ms the first time a VM calls it and keeps each one done for the life of
  the VM, so a test that calls it first in a fresh VM runs 500 ms, past its 400 ms
  per-test timeout (`min_ms: 400`), but each step alone is well under it.

  `PlainLib.AaaWarmTest` (named to run first in the baseline) pays that cost on the pool,
  so `PlainLib.CalcTest`'s recorded duration is a few milliseconds. `Calc.big?/1` leaves
  `10` unchecked, so three of its seven mutants survive on the warm pool. Each core
  survivor is then reconfirmed on a fresh worker with `CalcTest` alone, which times out
  there while `Slow` sets itself up. Before the fix the three were scored killed by
  timeout (a selection miss), and the run passed with core 100%. Now such a kill runs
  again where its tests have just passed with no mutant, and the three survive: core
  57.1%, exit 1, in the release lane and in the gate lane, where the second run reads
  the cache. `ColdStartWorkersTest` is the same with several workers.
  """
  use Juggernaut.IntegrationCase, async: false

  @moduletag :e2e

  alias Juggernaut.Acceptance
  alias Juggernaut.FixtureProject

  @moduletag timeout: 900_000
  @moduletag capture_log: true

  @calc """
  defmodule PlainLib.Calc do
    def big?(x), do: x > 10
  end
  """

  @slow ~S"""
  defmodule PlainLib.Slow do
    # Sets itself up on first use, one step at a time; each step is kept. Its keys are
    # strings, as a library's are: not the project's, so a worker keeps them between jobs.
    def ping do
      for step <- 1..2 do
        key = "slow library step #{step}"
        :persistent_term.get(key, nil) || (Process.sleep(250); :persistent_term.put(key, :done))
      end

      :pong
    end
  end
  """

  @calc_test """
  defmodule PlainLib.CalcTest do
    use ExUnit.Case

    # 10 is not checked, so `>` -> `>=`, 10 -> 11 and 10 -> 9 survive.
    test "big?" do
      assert PlainLib.Slow.ping() == :pong
      assert PlainLib.Calc.big?(20)
      refute PlainLib.Calc.big?(5)
    end
  end
  """

  @warm_test """
  defmodule PlainLib.AaaWarmTest do
    use ExUnit.Case

    test "the slow library answers", do: assert(PlainLib.Slow.ping() == :pong)
  end
  """

  @survivors ["integer", "integer", "relational"]

  setup_all do
    root = FixtureProject.copy!("plain_lib", "acceptance_cold_start")
    File.rm_rf!(Path.join(root, "lib/plain_lib"))
    File.rm_rf!(Path.join(root, "test/plain_lib"))

    for {path, source} <- [
          {"lib/plain_lib/calc.ex", @calc},
          {"lib/plain_lib/slow.ex", @slow},
          {"test/plain_lib/calc_test.exs", @calc_test},
          {"test/plain_lib/aaa_warm_test.exs", @warm_test},
          {".juggernaut.exs",
           """
           [
             core: ["lib/plain_lib/calc.ex"],
             timeout: [min_ms: 400],
             env: [{"MIX_TEST_PARTITION", "${MIX_TEST_PARTITION}_jg{worker}"}]
           ]
           """}
        ] do
      File.mkdir_p!(Path.dirname(Path.join(root, path)))
      File.write!(Path.join(root, path), source)
    end

    FixtureProject.commit!(root)
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(Mix.Shell.IO) end)
    ctx = Acceptance.ctx(root)
    argv = ~w(--files lib/plain_lib/calc.ex --workers 1 --no-server --format agent)

    release = Acceptance.run(Mix.Tasks.Juggernaut, argv ++ ~w(--lane release), ctx)
    File.rm_rf!(Path.join(root, "_build/juggernaut/coverage"))
    gate = Acceptance.run(Mix.Tasks.Juggernaut, argv, ctx)
    again = Acceptance.run(Mix.Tasks.Juggernaut, argv, ctx)
    %{release: release, gate: gate, again: again}
  end

  defp survived(document),
    do:
      for(
        %{"status" => "survived", "operator" => operator} <- document["survivors"],
        do: operator
      )
      |> Enum.sort()

  defp summary(outcome) do
    document = Acceptance.json(outcome)
    {elem(outcome, 0), document["summary"], survived(document)}
  end

  test "the release lane scores the three survivors survived and fails", context do
    assert {1, summary, @survivors} = summary(context.release)
    assert summary["verdict"] == "fail"
    assert summary["score"]["core"] == 57.1
    assert %{"killed" => 4, "survived" => 3, "timeout" => 0} = summary["counts"]
  end

  test "the gate lane with a fresh index does too, and writes no kill to the cache",
       context do
    assert {1, summary, @survivors} = summary(context.gate)
    assert summary["score"]["core"] == 57.1
    assert %{"survived" => 3, "timeout" => 0} = summary["counts"]
  end

  test "the next gate run reads the cache and still fails on the three", context do
    assert {1, summary, @survivors} = summary(context.again)
    assert summary["score"]["core"] == 57.1
    assert %{"survived" => 3, "timeout" => 0} = summary["counts"]
  end
end
