defmodule Mix.Tasks.Juggernaut.BootSetupStep do
  @moduledoc false
  # A setup step that runs code of the project, as the test alias's `run priv/seeds.exs`
  # does.
  use Mix.Task

  @impl true
  def run(_args) do
    Juggernaut.FootprintTarget.total(1)
    :ok
  end
end

defmodule Juggernaut.Peer.BootSetupTest do
  # The armed state and the trace session are VM-wide.
  use Juggernaut.UnitCase, async: false

  # Drives the worker-side harness (switch, recorder, snapshot) that a mutation worker
  # runs on: left out of Juggernaut's own mutation runs (test_helper.exs).
  @moduletag :harness

  alias Juggernaut.FootprintTarget
  alias Juggernaut.Peer.Boot
  alias Juggernaut.Peer.Footprint

  setup do
    Footprint.disarm()
    on_exit(&Footprint.disarm/0)
  end

  defp acc(switch) do
    %{
      opts: %{switch: switch, setup: ["juggernaut.boot_setup_step"], retries: 0, backoff_ms: 0},
      project: [app: :juggernaut, aliases: []]
    }
  end

  # HOL-610, round 4: arming at the setup stage (round 3), which only the end-to-end file
  # checked before.
  test "what a setup step runs is in what started, and arming itself is not" do
    assert {:ok, _acc} = Boot.setup(acc(0))
    boot = Footprint.take_boot()

    ran =
      for {"test/support/footprint_target.ex", FootprintTarget, fun, arity} <- boot,
          do: {fun, arity}

    assert Enum.sort(ran) == [double: 1, total: 1]
    assert for({_source, _module, :module_info, _arity} = ref <- boot, do: ref) == []
  end

  test "a boot-lane worker counts nothing as it starts" do
    assert {:ok, _acc} = Boot.setup(acc(1))
    assert Footprint.take_boot() == :incomplete
  end
end
