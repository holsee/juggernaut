defmodule Juggernaut.Peer.SwitchTest do
  # The switch is one :persistent_term key for the whole VM.
  use Juggernaut.UnitCase, async: false

  # Drives the worker-side harness (switch, recorder, snapshot) that a mutation worker
  # runs on: left out of Juggernaut's own mutation runs (test_helper.exs).
  @moduletag :harness

  alias Juggernaut.Peer.Recorder
  alias Juggernaut.Peer.Switch

  setup do
    on_exit(fn -> :persistent_term.erase(Switch.key()) end)
    :persistent_term.erase(Switch.key())
    :ok
  end

  test "with no switch set every site runs its original code" do
    assert Switch.active() == 0
    assert Switch.site(1, 3) == 0
  end

  test "a switch inside a site's block picks that branch, and only that site's" do
    Switch.set(18)
    assert Switch.site(17, 3) == 2
    assert Switch.site(17, 1) == 0
    assert Switch.site(19, 2) == 0
    assert Switch.site(16, 3) == 3
    assert Switch.site(18, 1) == 1
  end

  test "switch 0 turns every mutant off" do
    Switch.set(0)
    assert Switch.site(1, 5) == 0
  end

  test "probe mode hands each site's hit to the recorder and runs the original code" do
    on_exit(&Recorder.disarm/0)
    Recorder.start_job(self(), [])
    Switch.set(Switch.probe())

    assert Switch.site(4, 2) == 0
    assert Switch.site(4, 2) == 0
    assert Switch.site(9, 1) == 0
    assert Enum.map(Recorder.finish_job(), &elem(&1, 0)) == [4, 9]
  end

  test "a probe hit in a job whose hit table is gone is dropped, not raised" do
    on_exit(&Recorder.disarm/0)
    Recorder.start_job(self(), [])
    # The table dies with the process that holds it.
    holder = :persistent_term.get({Recorder, :holder})
    ref = Process.monitor(holder)
    Process.exit(holder, :kill)
    assert_receive {:DOWN, ^ref, :process, ^holder, :killed}
    assert :ets.whereis(:juggernaut_coverage) == :undefined

    Switch.set(Switch.probe())
    assert Switch.site(3, 1) == 0
  end
end
