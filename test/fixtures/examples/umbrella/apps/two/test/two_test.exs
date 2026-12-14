defmodule TwoTest do
  use ExUnit.Case, async: true

  test "big?/1 is true above five" do
    assert Two.big?(6)
    refute Two.big?(5)
  end
end
