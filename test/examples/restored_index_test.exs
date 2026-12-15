defmodule Juggernaut.Examples.RestoredIndexTest do
  @moduledoc """
  The example `library` (`test/fixtures/examples/library`) with a test that does not map
  to a source by name, `test/flows/fee_flow_test.exs`, as CI runs it (HOL-320): the
  coverage index is built on `main`, and only `_build/juggernaut/coverage` is restored
  into an empty `_build`, with no `LAYOUT`. The flow test is the only one that pins
  `fee(100)`, and `text.ex` is fully tested. A commit weakens the flow test and edits
  `text.ex` with its test: the restored index follows the flow test to `fee/1`, whose
  mutants it no longer kills, so the run fails (exit 1). The store is adopted, not moved
  aside.

  0.6.0 moved that store aside and started an empty one. The changed scope then followed
  the flow test by name to nothing, with only a `test_followed_by_name` warning, planned
  `text.ex` alone and passed (exit 0). The run on a lost index below shows the same pass,
  now with a warning that names the index moved aside, and `--require-index` refuses the
  flow test, which existed at the base: a lost index never passes silently.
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

  # The flow test alone pins fee(100); text.ex is fully tested.
  @calc_test """
  defmodule Library.CalcTest do
    use ExUnit.Case, async: true

    alias Library.Calc

    test "fee from just over 100" do
      assert Calc.fee(101) == 5
    end

    test "sign" do
      assert Calc.sign(3) == :positive
      assert Calc.sign(1) == :positive
      assert Calc.sign(0) == :zero
      assert Calc.sign(-1) == :negative
    end
  end
  """

  @text_test """
  defmodule Library.TextTest do
    use ExUnit.Case, async: true

    test "shout" do
      assert Library.Text.shout("hi") == "HI!"
    end
  end
  """

  setup_all do
    root =
      Example.copy!("library",
        as: "library_restored",
        files: [
          {"test/flows/fee_flow_test.exs", @flow},
          {"test/library/calc_test.exs", @calc_test},
          {"test/library/text_test.exs", @text_test}
        ]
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

    Example.write!(
      root,
      "test/library/text_test.exs",
      String.replace(@text_test, ~s("HI!"), ~s("HI!!"))
    )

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
    assert c.built.code == 0
    assert c.restored_old == []
    assert warnings(c.restored, "index_moved_aside") == []

    scope = c.restored.document["summary"]["scope"]
    refute Map.has_key?(scope, "index_moved_aside")
    assert scope["followed_by_name"] == []
    assert warnings(c.restored, "test_followed_by_name") == []
  end

  # What HOL-320 is about: the weakened flow test fails the run here, where 0.6.0 passed it.
  test "the weakened flow test fails the run", c do
    assert c.restored.code == 1
    assert c.restored.document["summary"]["verdict"] == "fail"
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
               "moved aside with its coverage index, #{run.index}, which is not used"
    end
  end

  test "--require-index then refuses the flow test, which existed at the base", c do
    assert c.refused.code == 2

    assert %{"kind" => "error", "error" => %{"type" => "usage", "message" => message}} =
             c.refused.document

    assert message =~ "does not know the changed test files"
    assert message =~ "test/flows/fee_flow_test.exs"
    assert message =~ "which existed at the base"
  end

  # As on 0.6.0, the lost index lets the weakened test pass; now the run names the index.
  test "without it, the run names the lost index, follows the flow test by name and passes",
       c do
    scope = c.lost.document["summary"]["scope"]
    assert scope["index_moved_aside"] == c.lost.index

    assert %{"test" => "test/flows/fee_flow_test.exs", "sources" => []} in scope[
             "followed_by_name"
           ]

    assert {c.lost.code, c.lost.document["summary"]["verdict"]} == {0, "pass"}
  end
end
