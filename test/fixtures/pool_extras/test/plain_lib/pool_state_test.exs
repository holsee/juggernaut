defmodule PlainLib.PoolStateTest do
  use ExUnit.Case

  test "changes the environment" do
    Application.put_env(:plain_lib, :jg_changed, :yes)
    Application.put_env(:logger, :jg_changed, :yes)
    System.put_env("JG_POOL_ADDED", "1")
    :persistent_term.put({PlainLib.Core, :jg_cached}, :changed)
    :persistent_term.put({:jg_library, :key}, :kept)
    assert Application.get_env(:plain_lib, :jg_changed) == :yes
  end

  test "sees the environment as it was at boot" do
    assert Application.get_env(:plain_lib, :jg_changed) == nil
    assert Application.get_env(:logger, :jg_changed) == nil
    assert System.get_env("JG_POOL_ADDED") == nil
    assert :persistent_term.get({PlainLib.Core, :jg_cached}, :none) == :none
  end
end
