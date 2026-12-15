defmodule Juggernaut.Examples.MonorepoTest do
  @moduledoc """
  The example `monorepo` (`test/fixtures/examples/monorepo`): the project in `app/`, a
  subdirectory of its repository, with a path dependency `shared/` beside it (F5). A run
  of the commit that changed `app/lib/app/price.ex` plans that file alone. The path
  dependency, inside the repository, is keyed by the cache, every file of it (its code is
  in `src/`, not `lib/`): a commit that changes only `shared/` reuses no result. The task
  runs in this VM, so the context names the path dependency (`Example.ctx/2`).
  """
  use Juggernaut.IntegrationCase, async: false

  alias Juggernaut.Example

  @moduletag :e2e
  @moduletag :example
  @moduletag timeout: 600_000
  @moduletag capture_log: true

  @price ~w(--files lib/app/price.ex --workers 2 --seed 7)

  setup_all do
    repo = Example.copy!("monorepo")

    Example.write!(repo, "app/lib/app/price.ex", """
    defmodule App.Price do
      @moduledoc "Prices with VAT, the rate from the shared code, rounded up."

      def gross(net), do: net + div(net * Shared.vat_rate() + 99, 100)
    end
    """)

    Example.commit!(repo, "round the VAT up")

    # The app's path dependency, as `mix juggernaut` run in app/ finds it in its mix.exs.
    ctx = Example.ctx(Path.join(repo, "app"), path_deps: [Path.join(repo, "shared")])
    run = Example.run(ctx, ~w(--since HEAD~1 --workers 2 --seed 7))
    again = Example.run(ctx, @price)

    Example.write!(repo, "shared/src/shared.ex", """
    defmodule Shared do
      @moduledoc "Code the app shares with others in the repository."

      def vat_rate, do: div(40, 2)
    end
    """)

    Example.commit!(repo, "write the rate as a sum")
    %{run: run, again: again, shared: Example.run(ctx, @price)}
  end

  test "the changed file alone is planned, the path dependency keyed", %{run: run} do
    summary = run.document["summary"]
    assert summary["scope"]["kind"] == "since" and summary["scope"]["files"] == 1
    assert Map.keys(summary["score"]["files"]) == ["lib/app/price.ex"]
    assert summary["reused"]["miss"]["unkeyed"] == []
    assert summary["cache_written"]["written"] == true
  end

  test "the rounding the tests do not reach survives (exit 1)", %{run: run} do
    summary = run.document["summary"]
    assert run.code == 1 and summary["verdict"] == "fail"

    assert Map.take(summary["counts"], ~w(mutants killed survived)) == %{
             "mutants" => 13,
             "killed" => 10,
             "survived" => 3
           }

    assert Enum.map(run.document["survivors"], & &1["id"]) == [
             "Price.gross/1:integer:1cd5514",
             "Price.gross/1:integer:c83ce8c",
             "Price.gross/1:integer:e57f8c0"
           ]
  end

  test "the next run reuses every result", %{again: run} do
    # A gate run reuses the other results and measures the cached kills again (HOL-610).
    summary = run.document["summary"]
    assert summary["counts"]["reused"] + summary["reused"]["verify"]["remeasured"] == 13
    assert run.document["summary"]["reused"]["miss"]["unkeyed"] == []
  end

  test "after a commit changing only the path dependency, nothing is reused (F5)", %{shared: run} do
    summary = run.document["summary"]
    assert summary["counts"]["reused"] == 0
    assert summary["reused"]["miss"]["unkeyed"] == []
    assert summary["reused"]["miss"]["globals"] =~ "shared/src/shared.ex"
    assert run.code == 1 and summary["counts"]["survived"] == 3
  end
end
