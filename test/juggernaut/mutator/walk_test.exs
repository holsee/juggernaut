defmodule Juggernaut.Mutator.WalkTest do
  @moduledoc """
  The walk's positions, flags and paths, seen through the mutants it leads to.
  """

  use Juggernaut.UnitCase, async: true

  import Juggernaut.MutatorHelpers

  alias Juggernaut.Mutator.ModuleScan
  alias Juggernaut.Mutator.Tails
  alias Juggernaut.Operators.Helpers
  alias Sourceror.Zipper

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

    test "the outer module comes first; only a clause after `@impl` implements a callback" do
      source = """
      defmodule M do
        def f(x), do: x
        @impl true
        def g(x), do: x

        defmodule N do
          def h(x), do: x
        end
      end
      """

      assert [%{module: M, clauses: clauses}, %{module: M.N}] =
               source |> Sourceror.parse_string!() |> ModuleScan.modules()

      assert for(c <- clauses, do: {c.name, c.impl?}) == [f: false, g: true]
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

  describe "Ecto query grammar (HOL-181)" do
    defp offered(code) do
      for m <- (module("import Ecto.Query
" <> code) |> mutate()).mutants,
          do: {m.original, m.replacement}
    end

    defp in_query(code) do
      for {original, replacement} <- offered(code),
          not String.starts_with?(original, ["from(", "\"orders\" |>"]),
          do: {original, replacement}
    end

    test "a from/2 query offers its clause values, not its bindings or clause keys" do
      code =
        ~S|def a(x), do: from(o in "orders", join: i in "items", on: i.order_id == o.id, | <>
          "where: o.shop == ^x, order_by: o.id, select: o.id)"

      assert in_query(code) == [
               {~S|"orders"|, ~S|""|},
               {~S|"orders"|, ~S|"juggernaut"|},
               {~S|"items"|, ~S|""|},
               {~S|"items"|, ~S|"juggernaut"|},
               {"i.order_id == o.id", "i.order_id != o.id"},
               {"i.order_id == o.id", "true"},
               {"i.order_id == o.id", "false"},
               {"o.shop == ^x", "o.shop != ^x"},
               {"o.shop == ^x", "true"},
               {"o.shop == ^x", "false"}
             ]
    end

    test "piped query macros offer no binding list, join qualifier or direction" do
      join =
        ~S{def q2(x), do: "orders" |> join(:inner, [o], i in "items", on: i.order_id == o.id) } <>
          "|> where([o], o.shop == ^x) |> select([o], o.state)"

      assert in_query(join) == [
               {~S|"orders"|, ~S|""|},
               {~S|"orders"|, ~S|"juggernaut"|},
               {~S|"items"|, ~S|""|},
               {~S|"items"|, ~S|"juggernaut"|},
               {"i.order_id == o.id", "i.order_id != o.id"},
               {"i.order_id == o.id", "true"},
               {"i.order_id == o.id", "false"},
               {"o.shop == ^x", "o.shop != ^x"},
               {"o.shop == ^x", "true"},
               {"o.shop == ^x", "false"}
             ]

      ordered =
        "def q3(x), do: \"orders\" |> where([o], o.total > ^x) |> order_by([o], desc: o.total) " <>
          "|> limit(10) |> select([o], o.total)"

      assert in_query(ordered) == [
               {~S|"orders"|, ~S|""|},
               {~S|"orders"|, ~S|"juggernaut"|},
               {"o.total > ^x", "o.total >= ^x"},
               {"o.total > ^x", "o.total < ^x"},
               {"o.total > ^x", "true"},
               {"o.total > ^x", "false"},
               {"10", "11"},
               {"10", "9"},
               {"10", "0"}
             ]
    end

    test "keys of update, join options, ordering keywords and dynamic bindings are grammar" do
      code = """
      def u(q), do: update(q, [o], set: [state: "void"], inc: [n: 1])
      def j(q), do: join(q, :left, [o], i in "items", on: i.id == o.id, as: :item)
      def d(x), do: dynamic([o], o.n > ^x)
      def f(x), do: from(o in "o", order_by: [asc: o.a, desc: o.b], distinct: [desc: o.c], where: o.n < x)
      def k(q), do: q |> distinct([o], asc: o.a) |> group_by([o], o.a)
      """

      originals = for {original, _replacement} <- offered(code), do: original

      for grammar <-
            ~w(set: state: inc: n: on: as: :left [o] asc: desc: distinct: order_by: where:) do
        refute grammar in originals, "offered #{grammar}"
      end

      refute Enum.any?(originals, &String.ends_with?(&1, ~S| in "items"|))
      refute ~S|o in "o"| in originals
      # The values are still offered.
      assert ~S|"void"| in originals and "1" in originals and ":item" in originals
      assert "i.id == o.id" in originals and "o.n > ^x" in originals and "o.n < x" in originals
    end

    test "a function of the module named like a query macro is ordinary code" do
      code = "def where(xs, f), do: Enum.filter(xs, f)
def g(xs), do: where([1], &(&1 > 0))"
      assert {"[1]", "[]"} in offered(code)
    end

    test "without Ecto.Query imported, a where/3 is ordinary code" do
      code = "def a(q, x), do: where(q, [x], x > 1)"
      plain = for m <- (code |> module() |> mutate()).mutants, do: {m.original, m.replacement}
      assert {"[x]", "[]"} in plain
      refute {"[x]", "[]"} in offered(code)
    end

    test "Ecto.Query calls outside the grammar, and a source without in, are code" do
      assert {"prefix:", "juggernaut:"} in offered(~S|def s(q), do: subquery(q, prefix: "p")|)
      assert {"n + 1", "n - 1"} in offered("def b(n), do: from(build(n + 1), where: true)")
    end

    test "from/2's update, windows, order_by and distinct clauses keep their grammar" do
      updated =
        offered(
          ~S|def u(x), do: from(o in "o", update: [set: [state: "void"]], | <>
            "windows: [w: [partition_by: o.a]])"
        )

      originals = for {original, _replacement} <- updated, do: original

      for grammar <- ~w(update: set: state: windows: w: partition_by:) do
        refute grammar in originals, "offered #{grammar}"
      end

      assert ~S|"void"| in originals

      # A direction computed at run time is code, and so is an expression under distinct.
      dynamic =
        offered(
          "def k(x), do: from(o in \"o\", order_by: [{if(x > 0, do: :asc, else: :desc), o.a}], " <>
            "distinct: [o.n + 1])"
        )

      assert {"x > 0", "x >= 0"} in dynamic and {"o.n + 1", "o.n - 1"} in dynamic

      # A key built by interpolation is still a key: it was offered as a broken string.
      keyed = offered(~S|def i(x), do: from(o in "o", order_by: ["#{x}_at": o.a])|)
      refute Enum.any?(keyed, fn {original, _} -> String.starts_with?(original, ~S|"#{x}|) end)

      # distinct: true is a flag, and a select's keyword list is code, not grammar.
      flags = offered(~S|def t(x), do: from(o in "o", distinct: true, select: [n: o.n])|)
      assert {"true", "false"} in flags and {"n:", "juggernaut:"} in flags
    end

    test "a fragment's SQL and an interval's unit are grammar inside a query (D-4)" do
      clauses =
        offered(
          ~S|def a(x), do: from(o in "o", where: fragment("lower(?)", o.name) == ^x and | <>
            ~S|o.at > ago(3, "day"), select: datetime_add(o.at, 2, "hour"))|
        )

      piped =
        offered(
          ~S{def b(q), do: q |> where([o], o.at < from_now(1, "week")) } <>
            ~S{|> where([o], o.d > date_add(o.d, 1, "month")) |> select([o], fragment("?", o.n + 1))}
        )

      originals = for {original, _replacement} <- clauses ++ piped, do: original

      for grammar <- [~S|"lower(?)"|, ~S|"day"|, ~S|"hour"|, ~S|"week"|, ~S|"month"|, ~S|"?"|] do
        refute grammar in originals, "offered #{grammar}"
      end

      # The counts and the fragment's arguments are code.
      assert "3" in originals and "2" in originals and "1" in originals
      assert "o.n + 1" in originals

      # Outside a query, a function named fragment or ago is ordinary code, also as the
      # argument of a call, or of a function value.
      plain =
        offered("""
        def fragment(s), do: s
        def ago(n, u), do: {n, u}
        def g(f), do: {List.wrap(fragment("x")), f.(ago(3, "day"))}
        """)

      assert {~S|"x"|, ~S|""|} in plain and {~S|"day"|, ~S|""|} in plain
    end

    # Review-0.6.0-d R2 (walk.ex:424): Ecto evaluates a pinned expression, and the queryable
    # at position 0 of a query macro, as Elixir, so there a project function named like an
    # Ecto.Query.API one keeps its literals.
    test "under a pin, and at a query macro's position 0, a local named like the API is code" do
      code = """
      def ago(n, unit), do: {n * 2, unit}
      def fragment(s), do: from(o in s)
      def pinned(x), do: from(o in "orders", where: o.n == ^elem(ago(x, "day"), 0), select: o.id)
      def pos0(x), do: where(fragment("ord" <> x), [o], o.n > 1)
      def piped(x), do: fragment("ord" <> x) |> where([o], o.at > ago(3, "week"))
      """

      originals = for {original, _replacement} <- offered(code), do: original
      assert ~S|"day"| in originals
      assert ~S|"ord"| in originals
      # Both sites: the call at position 0, and the one piped there.
      assert Enum.count(offered(code), &(&1 == {~S|"ord"|, ~S|""|})) == 2

      # A query expression is still the query language, outside the pin, and so is from's
      # binding at position 0.
      refute ~S|"week"| in originals

      source = offered(~S|def f(x), do: from(o in fragment("gen(?)", ^x), select: o.n)|)
      refute Enum.any?(source, fn {original, _replacement} -> original == ~S|"gen(?)"| end)
    end

    # The release 0.6.0 lane's survivors at ecto_grammar.ex:87: a macro without a binding
    # list holds its query at position 1, and dynamic/1 at position 0.
    test "the query of a macro without a binding list keeps the API's literal grammar" do
      code = """
      def w(q), do: where(q, fragment("w_sql"))
      def d, do: dynamic(fragment("d_sql"))
      def l(q), do: where(q, [o], fragment("l_sql")) |> limit(fragment("n_sql"))
      def e, do: fragment("e_sql")
      """

      originals = for {original, _replacement} <- offered(code), do: original
      # Outside a query a local fragment/1 is code.
      assert ~S|"e_sql"| in originals
      for sql <- ~w(w_sql d_sql l_sql n_sql), do: refute(~s|"#{sql}"| in originals)
    end

    test "each mutant's path leads from its clause to its original" do
      for code <- [
            ~S|def a(x), do: from(o in "orders", join: i in "items", on: i.order_id == o.id, | <>
              "where: o.shop == ^x, order_by: [asc: o.id], select: o.id)",
            ~S{def q(x), do: "orders" |> join(:inner, [o], i in "items", on: i.id == o.id) } <>
              "|> where([o], o.shop == ^x)",
            ~S|def u(q), do: update(q, [o], set: [state: "void"], inc: [n: 1])|,
            "def k(x), do: from(o in \"o\", order_by: [{if(x > 0, do: :asc, else: :desc), o.a}])",
            "def b(n), do: from(build(n + 1), distinct: true)"
          ] do
        {:ok, clause} = Sourceror.parse_string(code)
        mutants = ("import Ecto.Query\n" <> code) |> module() |> mutate()
        assert mutants.mutants != []

        for m <- mutants.mutants do
          assert Sourceror.to_string(node_at(clause, m.path), line_length: 1000) == m.original,
                 "#{m.original} at #{inspect(m.path)} in #{code}"
        end
      end
    end

    # The node at `path` (Zipper numbering) under `node`.
    defp node_at(node, path) do
      path
      |> Enum.reduce(Zipper.zip(node), fn i, z ->
        assert i >= 0, "a negative step in #{inspect(path)}"
        Enum.reduce(1..i//1, Zipper.down(z), fn _step, z -> Zipper.right(z) end)
      end)
      |> Zipper.node()
    end
  end
end
