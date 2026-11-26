defmodule Juggernaut.Acceptance.GenserverAppTest do
  @moduledoc """
  Acceptance on `test/fixtures/genserver_app` (a supervised singleton reached by calls,
  casts and a timer, a value built at boot, setup_all and on_exit coverage): a gate run of
  the singleton and the boot-time greeter with their known kills (boot kills included),
  survivors and exit code, then the analysis tasks, the dashboard and a second run.
  """
  use Juggernaut.IntegrationCase, async: false

  @moduletag :e2e

  alias Juggernaut.Acceptance
  alias Juggernaut.FixtureProject

  @moduletag timeout: 900_000
  @moduletag capture_log: true

  @files ~w(lib/genserver_app/counter.ex lib/genserver_app/greeter.ex)

  # Pinned from a recorded run (ids are stable: DESIGN.md §6): mutant id to its status
  # and kill kind.
  @known %{
    "Counter.bump/1:return_value:41862f3" => {:killed, :assertion},
    "Counter.init/1:convention:c2ecf6f" => {:killed, :boot},
    "Counter.init/1:tuple:cacf3b2" => {:killed, :boot},
    "Counter.init/1:integer:2a34be8" => {:survived, nil},
    "Greeter.init/1:return_value:0148345" => {:killed, :boot},
    "Greeter.init/1:string:7866276" => {:killed, :assertion},
    "Greeter.init/1:atom:c1c7476" => {:survived, nil},
    "Greeter.build/1:guard_drop:8c15d6f" => {:survived, nil},
    "Greeter.build/1:string:8afb3ca" => {:killed, :assertion}
  }

  setup_all do
    root = FixtureProject.copy!("genserver_app", "acceptance_genserver_app")
    on_exit(fn -> Mix.shell(Mix.Shell.IO) end)
    argv = Enum.flat_map(@files, &["--files", &1]) ++ ~w(--workers 2 --seed 7 --no-cache)
    Acceptance.scenario(Acceptance.ctx(root), argv)
  end

  test "the run scores the singleton and the boot lane", outcome do
    summary = outcome.document["summary"]
    # The known survivors fail the changed threshold, so the gate fails.
    assert {1, _out, _err} = outcome.run
    assert summary["exit_code"] == 1 and summary["verdict"] == "fail"
    assert summary["counts"]["harness_error"] == 0
    assert summary["kill_kinds"]["boot"] > 0
    assert summary["durations_ms"]["phases"]["boot_lane"] > 0
  end

  test "known mutants keep their status", outcome do
    Acceptance.assert_known(outcome, @known)
  end

  test "records, analysis tasks, the dashboard and the comparison", outcome do
    Acceptance.assert_common(outcome)
  end
end
