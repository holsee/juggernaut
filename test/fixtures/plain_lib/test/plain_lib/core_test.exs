defmodule PlainLib.CoreTest do
  use ExUnit.Case, async: true

  alias PlainLib.Core

  test "clamp keeps a value inside the bounds" do
    assert Core.clamp(5, 0, 10) == 5
    assert Core.clamp(-1, 0, 10) == 0
    assert Core.clamp(11, 0, 10) == 10
  end

  test "sign names the sign" do
    assert Core.sign(0) == :zero
    assert Core.sign(3) == :positive
    assert Core.sign(-3) == :negative
  end

  test "limit" do
    assert Core.limit() == 10
  end
end
