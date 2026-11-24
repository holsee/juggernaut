defmodule Juggernaut.Cache.FootprintTest do
  use ExUnit.Case, async: true

  alias Juggernaut.Cache.Footprint

  @source """
  defmodule Shop.Cart do
    @limit 10
    alias Shop.Item

    # The total of the items.
    def total(items), do: Enum.sum(Enum.map(items, &Item.price/1))

    def full?(items) when length(items) >= @limit, do: true
    def full?(_items), do: false

    defmodule Line do
      def qty(%{qty: qty}), do: qty
    end
  end
  """

  defp hashes(source), do: Footprint.file(source)
  defp fun(hashes, key), do: Footprint.resolve(hashes, key)

  test "keys name the module, the function and its arity" do
    assert Footprint.key(Shop.Cart, :total, 1) == "Elixir.Shop.Cart|total/1"
  end

  test "every function of every module, nested ones included, has a hash" do
    hashes = hashes(@source)

    assert Map.keys(hashes.functions) |> Enum.sort() == [
             "Elixir.Shop.Cart.Line|qty/1",
             "Elixir.Shop.Cart|full?/1",
             "Elixir.Shop.Cart|total/1"
           ]

    assert Map.keys(hashes.modules) |> Enum.sort() == [
             "Elixir.Shop.Cart",
             "Elixir.Shop.Cart.Line"
           ]
  end

  test "comments, blank lines and layout do not change a hash" do
    edited =
      @source
      |> String.replace("# The total of the items.", "# Sums the prices.\n")
      |> String.replace("def full?(_items), do: false", "def full?(_items) do\n    false\n  end")

    before = hashes(@source)
    later = hashes(edited)

    for key <- Map.keys(before.functions), do: assert(fun(before, key) == fun(later, key))
  end

  test "an edit in one function changes its hash only" do
    edited = String.replace(@source, "do: false", "do: nil")
    before = hashes(@source)
    later = hashes(edited)

    refute fun(before, "Elixir.Shop.Cart|full?/1") == fun(later, "Elixir.Shop.Cart|full?/1")
    assert fun(before, "Elixir.Shop.Cart|total/1") == fun(later, "Elixir.Shop.Cart|total/1")
    assert fun(before, "Elixir.Shop.Cart.Line|qty/1") == fun(later, "Elixir.Shop.Cart.Line|qty/1")
  end

  test "a change to the module's context (an attribute, an alias) changes all its functions" do
    for edited <- [
          String.replace(@source, "@limit 10", "@limit 11"),
          String.replace(@source, "alias Shop.Item", "alias Shop.Other, as: Item")
        ] do
      before = hashes(@source)
      later = hashes(edited)

      refute fun(before, "Elixir.Shop.Cart|total/1") == fun(later, "Elixir.Shop.Cart|total/1")
      refute fun(before, "Elixir.Shop.Cart|full?/1") == fun(later, "Elixir.Shop.Cart|full?/1")
      # The nested module has a context of its own.
      assert fun(before, "Elixir.Shop.Cart.Line|qty/1") ==
               fun(later, "Elixir.Shop.Cart.Line|qty/1")
    end
  end

  test "a function not written in the source resolves to its module's context" do
    hashes = hashes(@source)

    assert fun(hashes, "Elixir.Shop.Cart|__struct__/0") == hashes.modules["Elixir.Shop.Cart"]
    assert fun(hashes, "Elixir.Elsewhere|f/0") == "file:" <> hashes.sha
  end

  test "a source that does not parse resolves everything to its content" do
    hashes = hashes("defmodule Broken do def f(, do: 1 end")
    assert hashes.functions == %{}
    assert fun(hashes, "Elixir.Broken|f/0") == "file:" <> hashes.sha
  end

  describe "record/2 and stands?/2" do
    setup do
      root = Path.join(System.tmp_dir!(), "jg-footprint-#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join(root, "lib"))
      File.write!(Path.join(root, "lib/cart.ex"), @source)
      on_exit(fn -> File.rm_rf!(root) end)
      %{root: root}
    end

    defp current(root, recorded), do: Footprint.current(root, [recorded])

    test "a recorded footprint stands while its functions are unchanged", %{root: root} do
      recorded =
        Footprint.record(root, [
          {"lib/cart.ex", Shop.Cart, :total, 1},
          {"lib/cart.ex", Shop.Cart, :full?, 1}
        ])

      assert %{"lib/cart.ex" => %{"sha" => _sha, "functions" => functions}} = recorded
      assert map_size(functions) == 2
      assert Footprint.stands?(recorded, current(root, recorded))

      # Another function of the file changes: the footprint still stands.
      File.write!(
        Path.join(root, "lib/cart.ex"),
        String.replace(@source, "qty), do: qty", "qty), do: qty + 0")
      )

      assert Footprint.stands?(recorded, current(root, recorded))

      # One of its functions changes: it falls.
      File.write!(Path.join(root, "lib/cart.ex"), String.replace(@source, "do: false", "do: nil"))
      refute Footprint.stands?(recorded, current(root, recorded))
    end

    test "a deleted file brings its footprint down", %{root: root} do
      recorded = Footprint.record(root, [{"lib/cart.ex", Shop.Cart, :total, 1}])
      File.rm!(Path.join(root, "lib/cart.ex"))
      refute Footprint.stands?(recorded, current(root, recorded))
    end

    test "current/2 parses only the files whose content changed", %{root: root} do
      recorded = Footprint.record(root, [{"lib/cart.ex", Shop.Cart, :total, 1}])
      assert %{"lib/cart.ex" => %{hashes: nil}} = current(root, recorded)

      File.write!(Path.join(root, "lib/cart.ex"), @source <> "\n# trailing\n")
      assert %{"lib/cart.ex" => %{hashes: %{functions: _}}} = current(root, recorded)
      assert Footprint.stands?(recorded, current(root, recorded))
    end
  end
end
