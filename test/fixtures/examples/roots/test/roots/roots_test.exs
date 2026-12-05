defmodule RootsTest do
  use ExUnit.Case, async: true

  test "size" do
    assert Roots.size([1, 2]) == 2
  end
end
