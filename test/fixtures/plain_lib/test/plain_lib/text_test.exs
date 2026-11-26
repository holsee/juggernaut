defmodule PlainLib.TextTest do
  use ExUnit.Case, async: true

  alias PlainLib.Text

  # Deliberately weak: these leave survivors.
  test "shout ends with an exclamation mark" do
    assert String.ends_with?(Text.shout("hi"), "!")
  end

  test "words returns a list" do
    assert is_list(Text.words("a b"))
  end
end
