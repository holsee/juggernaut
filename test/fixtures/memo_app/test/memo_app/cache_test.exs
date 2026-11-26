defmodule MemoApp.CacheTest do
  use ExUnit.Case, async: false

  test "get scales once and remembers" do
    assert MemoApp.Cache.get(2) == 8
    assert MemoApp.Cache.get(3) == 13
    assert MemoApp.Cache.get(2) == 8
  end
end
