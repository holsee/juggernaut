defmodule PlainLib.PoolLeakTest do
  use ExUnit.Case

  test "leaks a named process" do
    pid = spawn(fn -> receive do: (:stop -> :ok) end)
    Process.register(pid, :jg_leaked)
    assert Process.whereis(:jg_leaked) == pid
  end
end
