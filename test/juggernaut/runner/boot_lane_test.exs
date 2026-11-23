defmodule Juggernaut.Runner.BootLaneTest do
  use ExUnit.Case, async: true

  alias Juggernaut.Error
  alias Juggernaut.Pool.Worker
  alias Juggernaut.Runner.BootLane

  defp lost(reason), do: Worker.boot_error(:boot, {:call, reason}, "")

  describe "boot_failure/2" do
    test "the app or the tests failing to load with the switch on is a boot kill" do
      for stage <- [:start, :tests], switched? <- [true, false] do
        error = Worker.boot_error(:boot, %{stage: stage, message: "no"}, "")
        assert BootLane.boot_failure(error, switched?) == {:killed, :boot, error.message}
      end
    end

    test "a peer that dies with the switch on is a crash kill" do
      error = lost({:exit, {:exit_status, 137}})
      assert BootLane.boot_failure(error, true) == {:killed, :crash, error.message}
    end

    test "a peer that hangs past the boot timeout with the switch on is a timeout kill" do
      error = lost({:exit, {:timeout, {:peer, :call, []}}})
      assert BootLane.boot_failure(error, true) == {:killed, :timeout, error.message}
    end

    test "a peer lost before the switch is on is an infrastructure error" do
      for reason <- [{:exit, :noconnection}, {:exit, {:timeout, {:peer, :call, []}}}] do
        error = lost(reason)
        assert BootLane.boot_failure(error, false) == {:error, error}
      end
    end

    test "a failure before the switch, or a peer that never started, is infrastructure" do
      for reason <- [%{stage: :project, message: "x"}, %{stage: :setup, message: "y"}] do
        error = Worker.boot_error(:boot, reason, "")
        assert {:error, %Error{type: :infrastructure}} = BootLane.boot_failure(error, true)
      end

      unstarted = Worker.boot_error(:boot, {:start, :enoent}, "")
      assert BootLane.boot_failure(unstarted, true) == {:error, unstarted}
    end
  end
end
