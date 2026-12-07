defmodule Juggernaut.Examples.RootsTest do
  @moduledoc """
  The example `roots` (`test/fixtures/examples/roots`): source under `lib/` and `gates/`,
  tests mirroring each under `test/` (HOL-193). A commit that changes only
  `test/gates/config_test.exs` plans `gates/config.ex` under the default `--changed`
  scope (base `main`), even on a fresh clone with no coverage index, and its run kills
  the mutant the new assertion catches. Without an index the test is followed by name,
  which the run warns of, and `--require-index` refuses (HOL-299). (`--since` plans
  changed clauses only, so it plans nothing for such a commit.)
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
      refused: Example.run(ctx, ~w(--changed --dry-run --require-index)),
      run: Example.run(ctx, ~w(--changed --workers 2 --seed 7))
    }
  end

  test "a test-only commit plans the source it tests, outside lib/ (HOL-193)", %{plan: plan} do
    assert plan.code == 0
    assert Enum.map(plan.document["by_file"], & &1["file"]) == ["gates/config.ex"]
    # With no coverage index the test is followed by name, a guess the plan warns of
    # (HOL-299).
    assert plan.document["warnings"] == [
             %{
               "code" => "test_followed_by_name",
               "message" =>
                 "the coverage index does not know the changed test " <>
                   "test/gates/config_test.exs, so it is followed by name: " <>
                   "gates/config.ex, whole",
               "file" => "test/gates/config_test.exs",
               "line" => nil
             }
           ]
  end

  test "--require-index refuses a test the index does not know (HOL-299)", %{refused: refused} do
    assert refused.code == 2

    assert %{"kind" => "error", "error" => %{"type" => "usage", "message" => message}} =
             refused.document

    assert message =~
             "does not know the changed test files test/gates/config_test.exs, which existed at the base, so"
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

    assert summary["scope"]["followed_by_name"] == [
             %{"test" => "test/gates/config_test.exs", "sources" => ["gates/config.ex"]}
           ]
  end
end
