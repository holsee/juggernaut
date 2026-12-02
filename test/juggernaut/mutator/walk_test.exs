defmodule Juggernaut.Mutator.WalkTest do
  @moduledoc """
  The walk's positions, flags and paths, seen through the mutants it leads to.
  """

  use Juggernaut.UnitCase, async: true

  import Juggernaut.MutatorHelpers

  alias Juggernaut.Mutator.ModuleScan
  alias Juggernaut.Mutator.Tails
  alias Juggernaut.Operators.Helpers

  defp mutants(code, families), do: (code |> module() |> mutate(families: families)).mutants

  defp summary(code, families) do
    for m <- mutants(code, families), do: {m.original, m.replacement, m.position, m.path}
  end

  describe "paths" do
    test "follow Zipper numbering from the clause node, one more step into a literal" do
      assert [{"1", "2", :runtime, [1, 0, 1, 0, 0]} | _rest] =
               summary("def f, do: [1]", [:integer])

      assert [{"a + 1", "a - 1", :runtime, [1, 0, 1]}] =
               summary("def f(a), do: a + 1", [:arithmetic])

      assert [{"1", _, :runtime, [1, 0, 1, 2]} | _] =
               summary("def f(m), do: Map.get(m, 1)", [:integer])
    end

    test "a pipe numbers the value piped in 0 and the stage 1" do
      assert [{"(a + 1)", _, :runtime, [1, 0, 1, 0]}, {"2 + 3", _, :runtime, [1, 0, 1, 1, 0]}] =
               summary("def f(a), do: (a + 1) |> max(2 + 3)", [:arithmetic])
    end

    test "dynamic calls walk their target and arguments" do
      code = "def f(g, m), do: {g.(1), m.key, apply(m, :f, [2])}"
      originals = for {o, _r, _p, _path} <- summary(code, [:integer]), do: o
      assert Enum.uniq(originals) == ["1", "2"]
    end
  end

  describe "positions" do
    test "no operand_swap of <> inside a match?/2 pattern, which would not compile" do
      code =
        ~S'def f(xs, s), do: {Enum.any?(xs, &match?(%{id: "m:" <> _}, &1)), match?(_, "a" <> s)}'

      assert for(m <- mutants(code, [:operand_swap]), do: m.original) == [~S|"a" <> s|]
    end

    test "no tuple mutant of a match?/2 pattern that binds a variable, which would not compile" do
      code = """
      def f(x, y) do
        {match?({:ok, info} when info > 1, x), match?({:ok, _}, x), match?({:ok, ^y}, x)}
      end
      """

      originals = for m <- mutants(code, [:tuple]), do: m.original
      assert "{:ok, info}" not in originals
      assert "{:ok, _}" in originals and "{:ok, ^y}" in originals

      # A map or a literal binds nothing; a name ending in _ still binds.
      code = "def f(x), do: {match?({:ok, %{}}, x), match?({:ok, x_} when x_ > 1, x), {x, 1}}"
      originals = for m <- mutants(code, [:tuple]), do: m.original
      assert "{:ok, %{}}" in originals and "{x, 1}" in originals
      assert "{:ok, x_}" not in originals
    end

    test "match, for and with patterns, receive and its after clause, and generator guards" do
      code = """
      def f(xs) do
        {:ok, "a"} = g()
        for {:ok, x} when x > 1 <- xs, do: x
        with {:ok, y} <- h(), do: y
        receive do
          {:msg, "b"} -> :got
        after
          100 -> :timeout
        end
      end
      """

      positions =
        for m <- mutants(code, [:string, :relational, :integer, :guard_drop]),
            do: {m.original, m.position}

      assert {~S|"a"|, :pattern} in positions
      assert {"x > 1", :guard} in positions
      assert {~S|"b"|, :pattern} in positions
      assert {"100", :runtime} in positions
    end

    test "try: do, rescue, catch, else and after" do
      code = """
      def f(x) do
        try do
          g(x)
        rescue
          ArgumentError -> 1
        catch
          :exit, _ -> 2
        else
          {:ok, v} -> v
        after
          h(3)
        end
      end
      """

      originals = for m <- mutants(code, [:integer]), do: m.original
      assert Enum.uniq(originals) == ["1", "2", "3"]
    end

    test "quote, module attribute reads, captures by name and directives are not walked" do
      code = """
      def f(x) do
        require Logger
        _ = quote do: 1 + 2
        _ = @attr
        _ = &Mod.fun/2
        Enum.map(x, &(&1 + 3))
      end
      """

      assert summary(code, [:arithmetic, :integer, :alias])
             |> Enum.map(&elem(&1, 0))
             |> Enum.uniq() ==
               ["(&1 + 3)", "3"]
    end

    test "structs, map updates and bitstrings: values only" do
      code = "def f(m, s), do: {%URI{m | host: \"h\"}, %{s | port: 1}, <<1::size(8), \"x\">>}"
      originals = for m <- mutants(code, [:string, :integer, :alias]), do: m.original
      assert Enum.uniq(originals) == [~S|"h"|, "1", ~S|"x"|]
    end

    test "keyword keys are atom sites, except block keys and struct fields" do
      code = """
      def f(m) do
        g(m, timeout: 1)
        _ = %{open?: true}
        _ = %URI{host: "h"}
        test "x" do
          :ok
        end
      end
      """

      keys =
        for m <- mutants(code, [:atom, :convention, :boolean]), m.original =~ ":", do: m.original

      assert "timeout:" in keys
      assert "open?:" in keys
      refute "host:" in keys
      refute "do:" in keys
      assert Enum.all?(mutants(code, [:boolean]), &(&1.original == "true"))
    end

    test "a module attribute read is a return path" do
      assert [{"@limit", "nil", :runtime, _path}, {"@limit", ":juggernaut", :runtime, _}] =
               summary("@limit 3\ndef f, do: @limit", [:return_value])
    end
  end

  describe "tails" do
    test "every branch of if, unless, case, cond, receive, with, try" do
      code = """
      def f(x) do
        if x, do: g(1), else: g(2)
      end
      def u(x) do
        unless x, do: g(3)
      end
      def c(x) do
        cond do
          x -> g(4)
        end
      end
      def r do
        receive do
          _ -> g(5)
        after
          0 -> g(6)
        end
      end
      def w(x) do
        with {:ok, v} <- x do
          g(v)
        else
          _ -> g(7)
        end
      end
      def t do
        try do
          g(8)
        else
          v -> g(v)
        rescue
          _ -> g(9)
        end
      end
      """

      tails = for m <- mutants(code, [:return_value]), m.variant == "empty", do: m.original
      assert tails == ~w[g(1) g(2) g(3) g(4) g(5) g(6) g(v) g(7) g(v) g(9)]
    end

    test "unit? sees raising and literal tails across clauses" do
      bodies = fn code -> code |> Sourceror.parse_string!() |> List.wrap() end
      assert Tails.unit?(bodies.(":ok"))
      assert Tails.unit?(bodies.("raise \"x\""))
      assert Tails.unit?(bodies.(":erlang.error(:x)"))
      refute Tails.unit?(bodies.("{:ok, 1}"))
      refute Tails.unit?([])
      assert Tails.unit?(bodies.("with {:ok, _} <- x, do: :ok, else: (_ -> nil)"))
      refute Tails.unit?(bodies.("with {:ok, _} <- x, do: :ok"))
      assert Tails.unit?(bodies.("try do\n :ok\nafter\n g()\nend"))
    end
  end

  describe "ModuleScan" do
    test "multi-aliases, `as:`, imports and uses" do
      source = """
      defmodule M do
        alias Foo.{Bar, Baz}
        alias Qux.Long, as: Short
        import Enum
        use GenServer
        def f, do: {Bar, Baz, Short}
      end
      """

      [info] = source |> Sourceror.parse_string!() |> ModuleScan.modules()
      assert info.aliases == %{[:Bar] => Foo.Bar, [:Baz] => Foo.Baz, [:Short] => Qux.Long}
      assert info.imports == [Enum, GenServer]
      assert info.genserver?
    end

    test "default arguments give every arity; heads without a name are skipped" do
      source = """
      defmodule M do
        def f(a, b \\\\ 1, c \\\\ 2), do: {a, b, c}
        def unquote(:g)(x), do: x
      end
      """

      [info] = source |> Sourceror.parse_string!() |> ModuleScan.modules()
      assert info.locals == MapSet.new([{:f, 1}, {:f, 2}, {:f, 3}])
      assert ModuleScan.head_call({:unquote, [], [:g]}) == {:ok, :unquote, [:g]}
      assert ModuleScan.head_call(1) == :error
    end
  end

  describe "operator helpers at run time" do
    test "pairs/1 maps each name to its partner on every module" do
      assert Helpers.pairs([{[A, B], [x: :y]}]) == %{
               {A, :x} => [:y],
               {A, :y} => [:x],
               {B, :x} => [:y],
               {B, :y} => [:x]
             }
    end
  end

  describe "families' remaining shapes" do
    test "collection_arity" do
      assert changes(
               "def f(x), do: {Enum.sort_by(x, & &1), Enum.count_until(x, & &1, 3)}",
               :collection_arity
             ) == [
               {"Enum.sort_by(x, & &1)", "Enum.reverse(x)", nil},
               {"Enum.count_until(x, & &1, 3)", "Enum.count_until(x, 3)", nil}
             ]

      assert changes("def f(m), do: Access.get_and_update(m, :a, & &1)", :collection_arity) == [
               {"Access.get_and_update(m, :a, & &1)", "Access.get(m, :a)", nil}
             ]
    end

    test "datetime: naive and UTC datetimes; unparseable sigils left alone" do
      assert changes(
               "def f, do: {~N[2024-01-01 10:00:00], ~U[2024-01-01 10:00:00Z], ~D[nope]}",
               :datetime
             ) == [
               {"~N[2024-01-01 10:00:00]", ~S|~N"2024-01-02T10:00:00"|, nil},
               {"~U[2024-01-01 10:00:00Z]", ~S|~U"2024-01-02T10:00:00Z"|, nil}
             ]
    end
  end
end
