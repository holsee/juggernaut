defmodule Juggernaut.Examples.RestoredIndexTest do
  @moduledoc """
  The example `library` (`test/fixtures/examples/library`) with a test that does not map
  to a source by name, `test/flows/fee_flow_test.exs`, as CI runs it (HOL-320): the
  coverage index is built on `main`, and only `_build/juggernaut/coverage` is restored
  into an empty `_build`, with no `LAYOUT`. A commit that weakens the flow test and edits
  an unrelated source then plans the functions the flow test ran, through the restored
  index: the store is adopted, not moved aside.
  Before HOL-320 the store was moved aside, the flow test followed nothing, and the run
  passed on the unrelated source alone, saying nothing.

  A store whose index does not read is moved aside with a warning naming the index, and
  `--require-index` then refuses the flow test, which existed at the base: a lost index
  never passes silently.
  """
  use Juggernaut.IntegrationCase, async: false

  alias Juggernaut.Example
  alias Juggernaut.Mutant
  alias Juggernaut.Store
  alias Juggernaut.Store.Layout

  @moduletag :e2e
  @moduletag :example
  @moduletag timeout: 600_000
  @moduletag capture_log: true

  @flags ~w(--workers 2 --seed 7 --no-cache)

  @flow """
  defmodule Library.FeeFlowTest do
    use ExUnit.Case, async: true

    test "an order over 100 pays the fee, one of 100 does not" do
      assert Library.Calc.fee(101) == 5
      assert Library.Calc.fee(100) == 0
    end
  end
  """

  setup_all do
    root =
      Example.copy!("library",
        as: "library_restored",
        files: [{"test/flows/fee_flow_test.exs", @flow}]
      )

    ctx = Example.ctx(root)
    store = Store.root(root)

    # The index CI builds and saves at the release tag.
    built = Example.run(ctx, ["--full" | @flags])
    true = File.regular?(Layout.coverage_index_file(store))

    # CI restores only coverage/ into an empty _build.
    saved = Path.join(Path.dirname(root), "library_restored_coverage")
    File.rm_rf!(saved)
    File.cp_r!(Path.join(store, "coverage"), saved)
    File.rm_rf!(Path.join(root, "_build"))
    File.mkdir_p!(store)
    File.cp_r!(saved, Path.join(store, "coverage"))

    Juggernaut.FixtureProject.git!(root, ["checkout", "-q", "-b", "work"])

    weakened = String.replace(@flow, "    assert Library.Calc.fee(100) == 0\n", "")
    true = weakened != @flow
    Example.write!(root, "test/flows/fee_flow_test.exs", weakened)

    text = File.read!(Path.join(root, "lib/library/text.ex"))
    Example.write!(root, "lib/library/text.ex", String.replace(text, ~s(<> "!"), ~s(<> "!!")))
    Example.commit!(root, "weaken the flow test, edit an unrelated source")

    restored = Example.run(ctx, ["--changed" | @flags])
    restored_mutants = Example.mutants(root)
    restored_old = Path.wildcard(store <> "-old-*")

    # The same store with an index that does not read: moved aside, and warned of.
    refused =
      with_lost_index(root, store, fn ->
        Example.run(ctx, ~w(--changed --require-index) ++ @flags)
      end)

    lost = with_lost_index(root, store, fn -> Example.run(ctx, ["--changed" | @flags]) end)

    %{
      built: built,
      restored: restored,
      restored_mutants: restored_mutants,
      restored_old: restored_old,
      refused: refused,
      lost: lost
    }
  end

  # What `fun` returns in an empty `_build` with an index that does not read, and where that
  # index is afterwards.
  defp with_lost_index(root, store, fun) do
    File.rm_rf!(Path.join(root, "_build"))
    File.mkdir_p!(Path.join(store, "coverage"))
    File.write!(Layout.coverage_index_file(store), "not an index")
    run = fun.()
    [old] = Path.wildcard(store <> "-old-*")
    Map.put(run, :index, Layout.coverage_index_file(old))
  end

  defp warnings(run, code),
    do: for(%{"event" => "warning", "code" => ^code} = event <- run.events, do: event)

  test "a store restored with coverage/ alone is adopted, and its index used", c do
    assert c.built.document["summary"]["scope"]["kind"] == "full"
    assert c.restored_old == []
    assert warnings(c.restored, "index_moved_aside") == []

    scope = c.restored.document["summary"]["scope"]
    refute Map.has_key?(scope, "index_moved_aside")
    assert scope["followed_by_name"] == []
    assert warnings(c.restored, "test_followed_by_name") == []
  end

  test "the changed flow test's functions are planned through the restored index", c do
    lines =
      for {%Mutant{file: "lib/library/calc.ex"} = mutant, _result} <- c.restored_mutants,
          into: MapSet.new(),
          do: Mutant.line(mutant)

    # fee/1, which the flow test ran; not sign/1, which it never called.
    assert MapSet.size(lines) > 0
    assert MapSet.subset?(lines, MapSet.new(4..5))
    files = c.restored_mutants |> Enum.map(fn {mutant, _} -> mutant.file end) |> Enum.uniq()
    assert Enum.sort(files) == ["lib/library/calc.ex", "lib/library/text.ex"]
  end

  test "a store whose index does not read is moved aside, and the index named", c do
    for run <- [c.refused, c.lost] do
      assert [%{"message" => message}] = warnings(run, "index_moved_aside")

      assert message =~
               "moved aside with its coverage index, #{run.index}, which this run did not use"
    end
  end

  test "--require-index then refuses the flow test, which existed at the base", c do
    assert c.refused.code == 2

    assert %{"kind" => "error", "error" => %{"type" => "usage", "message" => message}} =
             c.refused.document

    assert message =~
             "does not know the changed test files test/flows/fee_flow_test.exs, which existed " <>
               "at the base"
  end

  test "without it, the run names the lost index and followed the flow test by name", c do
    scope = c.lost.document["summary"]["scope"]
    assert scope["index_moved_aside"] == c.lost.index

    assert scope["followed_by_name"] == [
             %{"test" => "test/flows/fee_flow_test.exs", "sources" => []}
           ]
  end
end
