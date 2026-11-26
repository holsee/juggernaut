defmodule Juggernaut.Acceptance.TestLanesTest do
  @moduledoc """
  Test lanes end to end (E1, E3) on a copy of `test/fixtures/plain_lib` with one more
  test file, under `test/integration/` and tagged `:integration`, that kills three core
  mutants the unit tests leave alive. A gate run of the core file stages each mutant's
  tests, unit first: those three are killed only by integration tests, every other kill
  is a unit test's, and the agent document and `explain` name them.
  """
  use Juggernaut.IntegrationCase, async: false

  @moduletag :e2e

  alias Juggernaut.Acceptance
  alias Juggernaut.FixtureProject
  alias Juggernaut.Store
  alias Juggernaut.Store.Runs

  @moduletag timeout: 900_000
  @moduletag capture_log: true

  @edges """
  defmodule PlainLib.CoreEdgesTest do
    use ExUnit.Case, async: true

    @moduletag :integration

    alias PlainLib.Core

    test "clamp takes equal bounds and refuses crossed ones" do
      assert Core.clamp(5, 5, 5) == 5
      assert_raise FunctionClauseError, fn -> Core.clamp(5, 10, 0) end
    end

    test "sign of one either way" do
      assert Core.sign(1) == :positive
      assert Core.sign(-1) == :negative
    end
  end
  """

  # Core mutants the unit tests leave alive and the integration test kills.
  @integration_only [
    "Core.clamp/3:conditional:0e3ab98",
    "Core.clamp/3:relational:16d5b59",
    "Core.sign/1:integer:de761c8"
  ]

  # Equivalent: `sign(0)` is matched by the clause before, so these change nothing.
  @survivors ["Core.sign/1:integer:bcff824", "Core.sign/1:relational:6023ed2"]

  setup_all do
    root = FixtureProject.copy!("plain_lib", "acceptance_test_lanes")
    File.mkdir_p!(Path.join(root, "test/integration"))
    File.write!(Path.join(root, "test/integration/core_edges_test.exs"), @edges)

    File.write!(Path.join(root, ".juggernaut.exs"), """
    [
      core: ["lib/plain_lib/core.ex"],
      test_lanes: [integration: [tags: [:integration], timeout: [min_ms: 20_000]]]
    ]
    """)

    on_exit(fn -> Mix.shell(Mix.Shell.IO) end)
    Mix.shell(Mix.Shell.Process)
    ctx = Acceptance.ctx(root)
    argv = ~w(--files lib/plain_lib/core.ex --workers 2 --seed 7 --no-cache --no-server)
    agent = Acceptance.run(Mix.Tasks.Juggernaut, argv ++ ~w(--format agent), ctx)
    explain = Acceptance.run(Mix.Tasks.Juggernaut.Explain, ~w(de761c8 --format agent), ctx)
    {:ok, run} = Runs.load(Store.root(root), {:latest, 0})
    %{agent: agent, explain: explain, run: run, document: Acceptance.json(agent)}
  end

  test "the mutants only the integration test kills are killed, and listed apart", context do
    summary = context.document["summary"]
    # The two equivalent survivors fail the core rule; nothing else does.
    assert {1, _out, []} = context.agent
    assert Enum.map(context.document["survivors"], & &1["id"]) == @survivors
    assert summary["counts"]["integration_only"] == 3
    assert summary["counts"]["killed"] == 23
    assert Enum.map(context.document["integration_only"], & &1["id"]) == @integration_only

    assert Enum.all?(
             context.document["integration_only"],
             &(&1["killed_by"] =~ "test/integration/core_edges_test.exs:")
           )
  end

  test "every other kill is a unit test's, made before any integration test ran", context do
    kills =
      for mutant <- context.run.mutants,
          %{status: :killed} = result <- [context.run.results[mutant.id]],
          do: {mutant.id, result}

    {integration, unit} = Enum.split_with(kills, fn {_id, r} -> r.test_lane == :integration end)
    assert integration |> Enum.map(&elem(&1, 0)) |> Enum.sort() == @integration_only
    assert unit != []

    for {_id, result} <- unit do
      assert result.test_lane == :unit
      refute result.killed_by.file =~ "test/integration/"
      refute Enum.any?(result.tests, &(&1.file =~ "test/integration/"))
    end

    # An integration-only kill ran its unit tests first, and they all passed.
    for {_id, result} <- integration do
      {unit_tests, integration_tests} =
        Enum.split_with(result.tests, &(not (&1.file =~ "test/integration/")))

      assert Enum.all?(unit_tests, &(&1.outcome == :passed))
      assert Enum.any?(integration_tests, &(&1.outcome == :failed))
    end
  end

  test "explain names the kill's lane", context do
    assert {0, _out, []} = context.explain
    mutant = Acceptance.json(context.explain)["mutant"]
    assert mutant["test_lane"] == "integration"
    assert mutant["killed_by"]["id"] =~ "test/integration/core_edges_test.exs:"
  end
end
