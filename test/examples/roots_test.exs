defmodule Juggernaut.Examples.RootsTest do
  @moduledoc """
  The example `roots` (`test/fixtures/examples/roots`): source under `lib/` and `gates/`,
  tests mirroring each under `test/` (HOL-193). A commit that changes only
  `test/gates/config_test.exs` plans `gates/config.ex` under the default `--changed`
  scope (base `main`), even on a fresh clone with no coverage index, and its run kills
  the mutant the new assertion catches. (`--since` plans changed clauses only, so it
  plans nothing for such a commit.)
  """
  use Juggernaut.IntegrationCase, async: false

  alias Juggernaut.Example

  @moduletag :e2e
  @moduletag :example
  @moduletag timeout: 600_000
  @moduletag capture_log: true

  setup_all do
    repo = Example.copy!("roots")
    Juggernaut.FixtureProject.git!(repo, ["checkout", "-q", "-b", "work"])

    Example.write!(repo, "test/gates/config_test.exs", """
    defmodule Gates.ConfigTest do
      use ExUnit.Case, async: true

      test "passes at the threshold, not below it" do
        assert Gates.Config.passes?(80, 80)
        refute Gates.Config.passes?(79, 80)
      end
    end
    """)

    Example.commit!(repo, "test below the threshold")
    ctx = Example.ctx(repo)

    %{
      plan: Example.run(ctx, ~w(--changed --dry-run)),
      run: Example.run(ctx, ~w(--changed --workers 2 --seed 7))
    }
  end

  test "a test-only commit plans the source it tests, outside lib/ (HOL-193)", %{plan: plan} do
    assert plan.code == 0
    assert Enum.map(plan.document["by_file"], & &1["file"]) == ["gates/config.ex"]
    assert plan.document["warnings"] == []
  end

  test "its run kills every mutant of it, the core at 100 (exit 0)", %{run: run} do
    summary = run.document["summary"]
    assert run.code == 0 and summary["verdict"] == "pass"

    assert summary["score"] == %{
             "run" => 100.0,
             "core" => 100.0,
             "files" => %{"gates/config.ex" => 100.0}
           }

    assert summary["counts"]["mutants"] == summary["counts"]["killed"]
    assert summary["counts"]["mutants"] == 4
  end
end
