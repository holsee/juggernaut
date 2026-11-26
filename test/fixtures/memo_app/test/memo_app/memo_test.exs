defmodule MemoApp.MemoTest do
  use ExUnit.Case, async: false

  test "value computes once and remembers" do
    assert MemoApp.Memo.value(2) == 7
    assert MemoApp.Memo.value(4) == 13
    assert MemoApp.Memo.value(2) == 7
  end
end
