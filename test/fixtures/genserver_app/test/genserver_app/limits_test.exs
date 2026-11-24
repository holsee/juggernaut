defmodule GenserverApp.LimitsTest do
  use ExUnit.Case, async: true

  alias GenserverApp.Limits

  test "no limit set is the default" do
    assert Limits.limit(nil) == 10
  end

  test "a limit is capped at 100" do
    assert Limits.limit(3) == 3
    assert Limits.limit(100) == 100
    assert Limits.limit(101) == 100
  end

  test "the app keeps the limit it computed at boot" do
    assert Limits.stored() == 10
  end

  test "the window kept at boot is the window the function gives" do
    assert Limits.stored_window() == Limits.window(30)
  end
end
