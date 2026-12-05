defmodule Library.CalcTest do
  use ExUnit.Case, async: true

  alias Library.Calc

  test "fee from just over 100" do
    assert Calc.fee(100) == 0
    assert Calc.fee(101) == 5
  end

  test "sign" do
    assert Calc.sign(3) == :positive
    assert Calc.sign(1) == :positive
    assert Calc.sign(0) == :zero
    assert Calc.sign(-1) == :negative
  end
end
