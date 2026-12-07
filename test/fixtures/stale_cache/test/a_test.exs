defmodule ATest do
  use ExUnit.Case

  test "big?" do
    assert A.big?(11)
    refute A.big?(5)
  end
end
