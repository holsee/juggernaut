defmodule JuggernautTest do
  use ExUnit.Case, async: true

  test "reports the version declared in mix.exs" do
    assert Juggernaut.version() == Mix.Project.config()[:version]
    assert {:ok, %Version{}} = Version.parse(Juggernaut.version())
  end
end
