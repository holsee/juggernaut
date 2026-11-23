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
end
