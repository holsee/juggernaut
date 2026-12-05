defmodule Juggernaut.Examples.FilesTest do
  @moduledoc """
  The example `files` (`test/fixtures/examples/files`): six async tests that write files,
  each in its worker's own directory (named with `MIX_TEST_PARTITION`, as the
  configuration guide shows), run on one worker and on three. Three workers decide every
  mutant as one does: a kill only on three would be a false one, from workers breaking
  each other's files (F7).
  """
  use Juggernaut.IntegrationCase, async: false

  alias Juggernaut.Example

  @moduletag :e2e
  @moduletag :example
  @moduletag timeout: 600_000
  @moduletag capture_log: true

  setup_all do
    root = Example.copy!("files")
    ctx = Example.ctx(root)
    one = Example.run(ctx, ~w(--full --workers 1 --seed 7 --no-cache))
    one_recorded = Example.recorded(root)
    three = Example.run(ctx, ~w(--full --workers 3 --seed 7 --no-cache))
    %{one: one, three: three, one_recorded: one_recorded, three_recorded: Example.recorded(root)}
  end

  test "three workers decide every mutant as one does: no false kill (F7)", c do
    assert c.three_recorded == c.one_recorded
    assert c.three.code == c.one.code
  end

  test "the mutants the tests do not check survive (exit 1)", %{three: run} do
    summary = run.document["summary"]
    assert run.code == 1 and summary["verdict"] == "fail"

    assert Map.take(summary["counts"], ~w(mutants killed survived harness_error)) == %{
             "mutants" => 10,
             "killed" => 6,
             "survived" => 4,
             "harness_error" => 0
           }
  end
end
