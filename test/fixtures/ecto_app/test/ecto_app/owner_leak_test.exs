defmodule EctoApp.OwnerLeakTest do
  use ExUnit.Case

  # Starts a sandbox owner and never stops it: what a test killed mid-way leaves behind.
  test "leaves a sandbox owner alive" do
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(EctoApp.Repo)
    assert Process.alive?(pid)
  end
end
