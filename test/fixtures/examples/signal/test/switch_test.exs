defmodule SwitchTest do
  use ExUnit.Case, async: false

  # With the mutant on, the VM is killed by a signal from outside the tests, as the OOM
  # killer, a CI timeout or pkill would (F6): every time, so the retry dies too.
  test "on" do
    unless Switch.on?(), do: :os.cmd(~c"kill -KILL #{System.pid()}; sleep 30")
    assert Switch.on?()
  end
end
