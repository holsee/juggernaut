defmodule OneTest do
  use ExUnit.Case, async: true

  test "big?/1 is true above five" do
    assert One.big?(6)
    refute One.big?(5)
  end
end
