defmodule Juggernaut.Examples.SignalTest do
  @moduledoc """
  The example `signal` (`test/fixtures/examples/signal`): the only mutant makes its test
  kill the worker's VM with SIGKILL, as the OOM killer, a CI timeout or `pkill` would
  (F6). It runs once more on a fresh worker, dies again, and is left `unproven`: never a
  kill, and the core rule it could fail makes the run incomplete (exit 1).
  """
  use Juggernaut.IntegrationCase, async: false

  alias Juggernaut.Example

  @moduletag :e2e
  @moduletag :example
  @moduletag timeout: 600_000
  @moduletag capture_log: true

  setup_all do
    root = Example.copy!("signal")
    %{run: Example.run(Example.ctx(root), ~w(--full --workers 1 --seed 7 --no-cache))}
  end

  test "a mutant whose worker dies by SIGKILL twice is unproven, the run incomplete", %{run: run} do
    summary = run.document["summary"]
    assert run.code == 1 and summary["verdict"] == "incomplete"

    assert Map.take(summary["counts"], ~w(mutants killed unproven)) == %{
             "mutants" => 1,
             "killed" => 0,
             "unproven" => 1
           }

    assert summary["kill_kinds"]["crash"] == 0
    assert summary["signal_deaths"] == %{"SIGKILL" => 2}

    assert Enum.map(summary["failures"], &{&1["rule"], &1["file"], &1["threshold"]}) == [
             {"incomplete", "lib/switch.ex", 100}
           ]

    assert [%{"id" => "Switch.on?/0:boolean:32cd173", "status" => "unproven", "reason" => reason}] =
             run.document["not_scored"]

    assert reason =~ "the worker died by SIGKILL twice"
  end
end
