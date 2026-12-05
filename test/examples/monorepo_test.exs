defmodule Juggernaut.Examples.MonorepoTest do
  @moduledoc """
  The example `monorepo` (`test/fixtures/examples/monorepo`): the project in `app/`, a
  subdirectory of its repository, with a path dependency `shared/` beside it (F5). A run
  of the commit that changed `app/lib/app/price.ex` plans that file alone, and the path
  dependency, inside the repository, is keyed by the cache.
  """
  use Juggernaut.IntegrationCase, async: false

  alias Juggernaut.Example

  @moduletag :e2e
  @moduletag :example
  @moduletag timeout: 600_000
  @moduletag capture_log: true

  setup_all do
    repo = Example.copy!("monorepo")

    Example.write!(repo, "app/lib/app/price.ex", """
    defmodule App.Price do
      @moduledoc "Prices with VAT, the rate from the shared code, rounded up."

      def gross(net), do: net + div(net * Shared.vat_rate() + 99, 100)
    end
    """)

    Example.commit!(repo, "round the VAT up")
    ctx = Example.ctx(Path.join(repo, "app"))
    %{run: Example.run(ctx, ~w(--since HEAD~1 --workers 2 --seed 7))}
  end

  test "the changed file alone is planned, with the path dependency keyed", %{run: run} do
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
end
