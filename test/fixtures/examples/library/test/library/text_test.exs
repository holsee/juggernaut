defmodule Library.TextTest do
  use ExUnit.Case, async: true

  test "shout returns a string" do
    assert is_binary(Library.Text.shout("hi"))
  end
end
