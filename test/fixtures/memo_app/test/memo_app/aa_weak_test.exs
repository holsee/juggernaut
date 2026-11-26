defmodule MemoApp.AaWeakTest do
  # Probed first (by name, as no durations are known yet) and fills the server's memo
  # without checking a value: a later file whose probe job found the memo filled would
  # record no hit on `MemoApp.Math.scale/1`, and its mutants would survive on this file.
  use ExUnit.Case, async: false

  test "get gives an integer for 2" do
    assert is_integer(MemoApp.Cache.get(2))
  end

  test "get gives an integer for 3" do
    assert is_integer(MemoApp.Cache.get(3))
  end
end
