defmodule Juggernaut.Acceptance.PlainLibTest do
  @moduledoc """
  Acceptance on `test/fixtures/plain_lib` (pure modules, one weak test, ignores, a core
  module): a full gate run with its known kills, survivors and exit code, then the
  analysis tasks, the dashboard and a second run compared with the first.
  """
  use Juggernaut.IntegrationCase, async: false

  @moduletag :e2e

  alias Juggernaut.Acceptance
  alias Juggernaut.FixtureProject

  @moduletag timeout: 900_000
  @moduletag capture_log: true

  # Pinned from a recorded run (ids are stable: DESIGN.md §6): mutant id to its status
  # and kill kind.
  @known %{
    "Core.clamp/3:numeric:2ce85e7" => {:killed, :assertion},
    "Core.clamp/3:relational:15d6014" => {:killed, :exception},
    "Core.clamp/3:relational:16d5b59" => {:survived, nil},
    "Core.sign/1:clause_drop:93c3010" => {:killed, :exception},
    "Core.sign/1:integer:bcff824" => {:survived, nil},
    "Lookup.minors/1:relational:0cd775c" => {:no_coverage, nil},
    "Text.shout/1:call_removal:432e3d5" => {:survived, nil},
    "Text.shout/1:string:5436990" => {:killed, :assertion},
    "Text.words/1:collection:dc8c9ae" => {:ignored, nil},
    "Text.suffix/1:string:b213fe3" => {:ignored, nil}
  }

  setup_all do
    root = FixtureProject.copy!("plain_lib", "acceptance_plain_lib")
    on_exit(fn -> Mix.shell(Mix.Shell.IO) end)
    Acceptance.scenario(Acceptance.ctx(root), ~w(--full --workers 2 --seed 7 --no-cache))
  end

  test "the gate fails on the known survivors, with every kill controlled", outcome do
    summary = outcome.document["summary"]
    assert {1, _out, []} = outcome.run
    assert summary["verdict"] == "fail"

    assert Map.take(summary["counts"], ~w(mutants killed survived no_coverage ignored harness_error)) ==
             %{
               "mutants" => 72,
               "killed" => 27,
               "survived" => 9,
               "no_coverage" => 33,
               "ignored" => 3,
               "harness_error" => 0
             }

    assert Enum.map(summary["failures"], &{&1["rule"], &1["file"]}) == [
             {"core", "lib/plain_lib/core.ex"},
             {"changed", "lib/plain_lib/lookup.ex"},
             {"changed", "lib/plain_lib/text.ex"}
           ]
  end

  test "known mutants keep their status", outcome do
    Acceptance.assert_known(outcome, @known)
  end

  test "explain shows a survivor's tests and the command that re-checks it", outcome do
    {0, [json], []} = outcome.explain
    mutant = Jason.decode!(json)["mutant"]
    assert mutant["status"] == "survived"
    assert mutant["verify"] =~ "mix juggernaut.check "
  end

  test "records, analysis tasks, the dashboard and the comparison", outcome do
    Acceptance.assert_common(outcome)
  end

end
