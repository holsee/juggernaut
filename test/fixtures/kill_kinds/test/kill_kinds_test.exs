defmodule KillKindsTest do
  # Each test fails in its own way when KillKinds.value/0 is not 1; each passes as written.
  use ExUnit.Case, async: false

  test "assertion" do
    assert KillKinds.value() == 1
  end

  test "exception" do
    assert Map.fetch!(%{1 => :one}, KillKinds.value()) == :one
  end

  test "throw" do
    if KillKinds.value() != 1, do: throw(:mutated)
    assert KillKinds.value() == 1
  end

  test "timeout" do
    if KillKinds.value() != 1, do: Process.sleep(:infinity)
    assert KillKinds.value() == 1
  end

  test "linked exit" do
    if KillKinds.value() != 1 do
      spawn_link(fn -> exit(:boom) end)
      Process.sleep(:infinity)
    end

    assert KillKinds.value() == 1
  end

  test "halt" do
    if KillKinds.value() != 1, do: System.halt(1)
    assert KillKinds.value() == 1
  end

  # The VM killed by a signal, as the OOM killer, CI or pkill would (F6): every time, so
  # the retry on a fresh worker dies too.
  test "sigkill" do
    if KillKinds.value() != 1, do: :os.cmd(~c"kill -KILL #{System.pid()}; sleep 30")
    assert KillKinds.value() == 1
  end

  test "sigterm" do
    if KillKinds.value() != 1, do: :os.cmd(~c"kill -TERM #{System.pid()}; sleep 30")
    assert KillKinds.value() == 1
  end

  # A VM that aborts itself (SIGABRT): the mutant's own doing.
  test "abort" do
    if KillKinds.value() != 1, do: :erlang.halt(:abort)
    assert KillKinds.value() == 1
  end
end
