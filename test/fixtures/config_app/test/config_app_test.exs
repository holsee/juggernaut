defmodule ConfigAppTest do
  use ExUnit.Case, async: true

  test "greets with the configured word" do
    assert ConfigApp.greet("Ada") == "configured, Ada"
  end
end
