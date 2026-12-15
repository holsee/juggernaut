defmodule Juggernaut.Examples.DataTest do
  @moduledoc """
  The example `data` (`test/fixtures/examples/data`): code that reads a data file under
  `lib/` at run time (F4). A gate run on the clean tree writes the cache; after a commit
  that changes only the data file, the next run reuses nothing and says why.
  """
  use Juggernaut.IntegrationCase, async: false

  alias Juggernaut.Example

  @moduletag :e2e
  @moduletag :example
  @moduletag timeout: 600_000
  @moduletag capture_log: true

  setup_all do
    root = Example.copy!("data")
    ctx = Example.ctx(root)
    first = Example.run(ctx, ~w(--full --workers 2 --seed 7))
    again = Example.run(ctx, ~w(--full --workers 2 --seed 7))
    Example.write!(root, "lib/data/limit.txt", "12\n")
    Example.commit!(root, "raise the limit")
    %{first: first, again: again, changed: Example.run(ctx, ~w(--full --workers 2 --seed 7))}
  end

  test "a run on the clean tree writes the cache, and the next one reuses it all", c do
    assert c.first.document["summary"]["cache_written"] == %{
             "written" => true,
             "entries" => 9,
             "reason" => nil
           }

    # A gate run reuses the other results and measures the cached kills again (HOL-610).
    summary = c.again.document["summary"]
    assert summary["counts"]["reused"] + summary["reused"]["verify"]["remeasured"] == 9
  end

  test "after a commit changing only the data file, nothing is reused, and it says why", c do
    summary = c.changed.document["summary"]
    assert summary["counts"]["reused"] == 0
    assert summary["reused"]["miss"]["globals"] == "data files changed: lib/data/limit.txt"
    assert summary["reused"]["miss"]["mutants"] == %{"new" => 9}
  end

  test "each run gives the same verdict: one survivor (exit 1)", c do
    for run <- [c.first, c.again, c.changed] do
      summary = run.document["summary"]
      assert run.code == 1 and summary["verdict"] == "fail"

      assert Map.take(summary["counts"], ~w(mutants killed survived)) == %{
               "mutants" => 9,
               "killed" => 8,
               "survived" => 1
             }
    end
  end
end
