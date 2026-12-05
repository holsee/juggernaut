defmodule Data.LimitTest do
  use ExUnit.Case, async: true

  test "over the limit" do
    assert Data.Limit.over?(16)
    refute Data.Limit.over?(5)
  end
end
