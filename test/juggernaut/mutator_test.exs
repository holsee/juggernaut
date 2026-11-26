defmodule Juggernaut.MutatorTest do
  use Juggernaut.UnitCase, async: true

  import Juggernaut.MutatorHelpers

  alias Juggernaut.Error
  alias Juggernaut.Mutant
  alias Juggernaut.Mutator
  alias Juggernaut.Routing

  @source """
  defmodule Shop.Cart do
    alias Shop.Item

    @fee 2

    def total(items) when is_list(items) do
      items |> Enum.map(&Item.price/1) |> Enum.sum()
    end

    def total(_other), do: 0

    defp fee(amount), do: amount + @fee
  end
  """

  defp keys(source, families \\ [:arithmetic, :integer, :collection]) do
    source
    |> mutate(families: families)
    |> Map.fetch!(:mutants)
    |> Map.new(&{&1.key, &1.replacement})
  end

  describe "mutate/3" do
    test "builds mutants with their place, text, diff and identity" do
      result = mutate(@source, families: [:arithmetic])
      assert [%Mutant{} = mutant] = result.mutants

      assert mutant.module == Shop.Cart
      assert mutant.function == {:fee, 1}
      assert mutant.clause == 0
      assert mutant.path == [1, 0, 1]
      assert mutant.operator == :arithmetic
      assert mutant.variant == "-"
      assert mutant.category == :operator
      assert mutant.position == :runtime
      assert mutant.location == %{start: {12, 25}, end: {12, 38}}
      assert mutant.original == "amount + @fee"
      assert mutant.replacement == "amount - @fee"
      assert mutant.file == "lib/t.ex"
      assert mutant.key == mutant.id
      assert mutant.key =~ "Elixir.Shop.Cart|fee/1|c0|p1.0.1|arithmetic:-|r"
      assert mutant.diff =~ "+  defp fee(amount), do: amount - @fee\n"
      refute mutant.core?
      assert mutant.ignore == nil
    end

    test "clause indices count the clauses of one name and arity in source order" do
      clauses = mutate(@source, families: [:clause_drop]).mutants
      assert Enum.map(clauses, &{&1.function, &1.clause}) == [{{:total, 1}, 0}, {{:total, 1}, 1}]
    end

    test "module-body code is counted as compile-time, never mutated" do
      result = mutate(@source, families: [:integer])
      assert Enum.map(result.mutants, &Mutant.line/1) == [10, 10]
      assert result.compile_time == 3
    end

    test "lists each clause with its lines" do
      assert %{clauses: clauses} = mutate(@source)

      assert clauses == [
               %{module: Shop.Cart, function: {:total, 1}, clause: 0, lines: 6..8},
               %{module: Shop.Cart, function: {:total, 1}, clause: 1, lines: 10..10},
               %{module: Shop.Cart, function: {:fee, 1}, clause: 0, lines: 12..12}
             ]
    end

    test "nested modules and defimpl are named as Elixir names them" do
      source = """
      defmodule A do
        defmodule B do
          def f, do: 1
        end
        defimpl String.Chars, for: A do
          def to_string(_a), do: "a"
        end
      end
      """

      modules =
        source
        |> mutate(families: [:integer, :string])
        |> Map.fetch!(:mutants)
        |> Enum.map(& &1.module)
        |> Enum.uniq()

      assert Enum.sort(modules) == [A.B, String.Chars.A]
    end

    test "a file that does not parse is a usage error naming the file and position" do
      assert {:error, %Error{type: :usage} = error} =
               Mutator.mutate(
                 "lib/bad.ex",
                 "defmodule A do\n  def f(, do: 1\nend\n",
                 Mutator.default_opts()
               )

      assert error.message =~ ~r/\Alib\/bad\.ex:2:\d+: /
      assert error.details.file == "lib/bad.ex"
    end
  end

  describe "stable keys" do
    test "an edit outside a clause keeps every key in it" do
      before = keys(@source)

      edited =
        @source
        |> String.replace(
          "  @fee 2\n",
          "  @fee 2\n\n  @doc \"Totals.\"\n  def helper, do: 1 + 2\n"
        )
        |> keys()

      for {key, _replacement} <- before, do: assert(Map.has_key?(edited, key), key)
    end

    test "an edit inside a clause changes the keys of what it touches" do
      before = keys(@source)
      edited = @source |> String.replace("amount + @fee", "@fee + amount") |> keys()
      [fee_key] = for {key, _} <- before, key =~ "fee/1", do: key
      refute Map.has_key?(edited, fee_key)
    end

    test "adding a clause before another of the same name shifts its clause index" do
      edited =
        @source
        |> String.replace("  def total(_other)", "  def total(nil), do: 1\n  def total(_other)")
        |> keys()

      before = keys(@source)
      [old] = for {key, "1"} <- before, key =~ "total/1|c1", do: key
      refute Map.has_key?(edited, old)
      assert Enum.any?(edited, fn {key, _} -> key =~ "total/1|c2" end)
    end
  end

  describe "deduplication" do
    test "identical mutants are made once" do
      source = module("def f(a), do: a + 1")
      mutants = mutate(source).mutants
      assert length(Enum.uniq_by(mutants, & &1.key)) == length(mutants)
    end
  end

  describe "captures" do
    test "a parenthesised capture body keeps its placeholders, as a bare one does" do
      for body <- ["&(not ok?(&1))", "& not ok?(&1)"] do
        source = module("def f(list), do: Enum.find(list, #{body})
defp ok?(x), do: x")
        mutants = mutate(source, families: [:conditional, :logical]).mutants

        assert Enum.map(mutants, &{&1.operator, &1.original, &1.replacement}) ==
                 [{:logical, "not ok?(&1)", "ok?(&1)"}],
               body
      end
    end
  end

  describe "the inner lane" do
    test "keeps one mutant per line, the first by family order, outside core files" do
      source = module("def f(a) do\n  a + 1\nend")
      gate = mutate(source, families: [:arithmetic, :integer, :return_value]).mutants

      inner =
        mutate(source, families: [:arithmetic, :integer, :return_value], lane: :inner).mutants

      assert length(gate) > 1
      assert Enum.map(inner, &{&1.operator, &1.replacement}) == [{:arithmetic, "a - 1"}]
    end

    test "keeps every mutant of a core file" do
      source = module("def f(a) do\n  a + 1\nend")

      opts = [
        families: [:arithmetic, :integer],
        lane: :inner,
        core?: fn _file, _module -> true end
      ]

      assert length(mutate(source, opts).mutants) == 3
      assert Enum.all?(mutate(source, opts).mutants, & &1.core?)
    end

    test "skips arid calls when routed for the inner lane" do
      source =
        module("""
        require Logger
        def f(a) do
          Logger.info("n=" <> a)
          IO.puts("x")
          raise ArgumentError, "bad"
        end
        """)

      arid = Routing.new([], true)
      assert mutate(source, families: [:string], routing: arid).mutants == []
      assert length(mutate(source, families: [:string]).mutants) == 6
    end

    test "arid routing can depend on the enclosing module" do
      source =
        module("def f, do: IO.puts(\"x\")") <>
          "\n" <>
          "defmodule U do\n" <>
          "  def g, do: IO.puts(\"y\")\nend\n"

      arid = Routing.new([], &(&1 != T))
      mutants = mutate(source, families: [:string], routing: arid).mutants
      assert Enum.map(mutants, &{&1.module, &1.original}) == [{T, ~S|"x"|}, {T, ~S|"x"|}]
    end

    test "an ignore on a line arid routing removes is still used" do
      source =
        module("""
        def f do
          # mutare:ignore[string] log text
          IO.puts("hello")
          # mutare:ignore[string] really unused
          :ok
        end
        """)

      for routing <- [Routing.new([], false), Routing.new([], true)] do
        warnings = mutate(source, families: [:string], routing: routing).warnings
        assert [%{code: :unused, line: 5}] = warnings
      end
    end
  end

  describe "assign_ids/1" do
    test "gives short ids unique within the run" do
      mutants = @source |> mutate() |> Map.fetch!(:mutants) |> Mutator.assign_ids()
      ids = Enum.map(mutants, & &1.id)
      assert length(Enum.uniq(ids)) == length(ids)
      assert Enum.all?(ids, &(&1 =~ ~r/\ACart\.\w+\/1:\w+:[0-9a-f]{7,}\z/))
    end
  end
end
