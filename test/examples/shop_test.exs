defmodule Juggernaut.Examples.ShopTest do
  @moduledoc """
  The example `shop` (`test/fixtures/examples/shop`): a Phoenix-style app (a context with
  Ecto queries, a web layer, `config/`, `test/support`) with the `raw_calls` an Ecto
  project has. The query grammar is left alone, so no mutant is lost to a compile error or
  to the compile budget (F1), while the values a query pins, piped into a raw call or not,
  are still mutated and killed (F2). The weakly tested web layer fails the run.
  """
  use Juggernaut.IntegrationCase, async: false

  alias Juggernaut.Example

  @moduletag :e2e
  @moduletag :example
  @moduletag timeout: 600_000
  @moduletag capture_log: true

  @orders "lib/shop/orders.ex"

  setup_all do
    root = Example.copy!("shop")
    deps = Example.deps!(root, "shop")

    run =
      Example.run(Example.ctx(root, deps_path: deps), ~w(--full --workers 2 --seed 7 --no-cache))

    %{run: run, mutants: Example.mutants(root)}
  end

  test "the run fails on the web layer alone (exit 1)", %{run: run} do
    summary = run.document["summary"]
    assert run.code == 1 and summary["verdict"] == "fail"

    assert Map.take(
             summary["counts"],
             ~w(mutants killed survived compile_error unproven harness_error)
           ) ==
             %{
               "mutants" => 45,
               "killed" => 40,
               "survived" => 5,
               "compile_error" => 0,
               "unproven" => 0,
               "harness_error" => 0
             }

    assert summary["score"]["files"] == %{@orders => 100.0, "lib/shop_web/price_view.ex" => 50.0}
    assert summary["score"]["core"] == 100.0

    assert Enum.map(summary["failures"], &{&1["rule"], &1["file"]}) == [
             {"changed", "lib/shop_web/price_view.ex"}
           ]

    assert run.document["not_scored"] == []
  end

  test "the values the queries pin are mutated and killed, piped or not", %{mutants: mutants} do
    # `^(min * 100)` in a keyword query (line 8), and the filter piped into a raw call
    # (line 14).
    for line <- [8, 14] do
      on_line =
        for {%{file: @orders} = m, result} <- mutants,
            elem(m.location.start, 0) == line,
            do: result.status

      assert on_line != [], "no mutant of #{@orders}:#{line}"
      assert Enum.all?(on_line, &(&1 == :killed)), "#{@orders}:#{line}: #{inspect(on_line)}"
    end
  end
end
