defmodule Juggernaut.Peer.RunnerSwitchTest do
  # The switch and the recorder are global to the VM.
  use Juggernaut.UnitCase, async: false

  # Drives the worker-side harness (switch, recorder, snapshot) that a mutation worker
  # runs on: left out of Juggernaut's own mutation runs (test_helper.exs).
  @moduletag :harness

  alias Juggernaut.Peer.Recorder
  alias Juggernaut.Peer.Runner
  alias Juggernaut.Peer.Switch
  alias Juggernaut.RecorderServer

  setup do
    on_exit(fn ->
      Switch.set(0)
      Recorder.disarm()
    end)

    {:ok, server} = RecorderServer.start()
    on_exit(fn -> Process.exit(server, :kill) end)
    %{server: server}
  end

  defp debug_installed?(server) do
    {:status, _pid, _module, [_dictionary, _sys_state, _parent, debug | _misc]} =
      :sys.get_status(server)

    List.keymember?(debug, Recorder, 0)
  end

  test "a probe returns the job's hits and leaves the switch off and the servers unwatched",
       %{server: server} do
    assert {:ran, hits} =
             Runner.switched(Switch.probe(), [], fn ->
               assert Switch.active() == Switch.probe()
               assert Recorder.watch([server]) == [server]
               Recorder.hit(3)
               :ran
             end)

    assert [{3, _label}] = hits
    assert Switch.active() == 0
    refute debug_installed?(server)
  end

  test "a probe that raises still turns the switch off and removes the debug functions",
       %{server: server} do
    assert_raise RuntimeError, "boom", fn ->
      Runner.switched(Switch.probe(), [], fn ->
        Recorder.watch([server])
        raise "boom"
      end)
    end

    assert Switch.active() == 0
    refute debug_installed?(server)
    Recorder.hit(4)
    assert Recorder.finish_job() == []
  end

  test "a mutant's switch is on only while the function runs, and records no hits" do
    assert Runner.switched(12, [], fn -> Switch.active() end) == {12, []}
    assert Switch.active() == 0
    assert catch_throw(Runner.switched(12, [], fn -> throw(:out) end)) == :out
    assert Switch.active() == 0
  end
end
