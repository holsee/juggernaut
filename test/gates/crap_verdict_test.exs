defmodule Juggernaut.Gates.CrapVerdictTest do
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Gates.CrapVerdict

  defp row(score), do: %{file: "lib/a.ex", module: A, function: :f, arity: 1, score: score}

  test "passes exactly at the maximum" do
    assert %{failures: []} = CrapVerdict.decide([row(12.0), row(11.0)], 12, 4)
  end

  test "fails above the maximum" do
    assert %{failures: [%{score: 12.5}]} = CrapVerdict.decide([row(12.5), row(1.0)], 12, 4)
  end

  test "reports above the ideal without failing" do
    verdict = CrapVerdict.decide([row(4.0), row(4.5), row(12.0)], 12, 4)
    assert verdict.failures == []
    assert Enum.map(verdict.above_ideal, & &1.score) == [4.5, 12.0]
  end

  test "a row without a numeric score is a failure and is not reported above the ideal" do
    verdict = CrapVerdict.decide([row(nil)], 12, 4)
    assert [%{score: nil}] = verdict.failures
    assert verdict.above_ideal == []
  end

  test "describes a row" do
    assert CrapVerdict.describe(row(3.5)) == "lib/a.ex A.f/1 score=3.5"
  end
end
