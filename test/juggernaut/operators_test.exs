defmodule Juggernaut.OperatorsTest do
  @moduledoc """
  Golden inventories: for each of the 47 families, the exact mutants it makes on a small
  piece of code (`{original, replacement, variant}`), including pattern and guard
  positions and the cases each family leaves alone.
  """

  use Juggernaut.UnitCase, async: true

  import Juggernaut.MutatorHelpers

  alias Juggernaut.Operators.Catalog
  alias Juggernaut.Operators.Registry

  test "every catalogued family has a module with the catalogued name and category" do
    for family <- Catalog.families() do
      module = Registry.module(family)
      assert module.name() == family
      assert module.category() == Catalog.category(family)
      assert is_list(module.variants())
      assert module.positions() -- [:runtime, :pattern, :guard] == []
    end

    assert length(Registry.modules()) == 47
  end

  describe "operator families" do
    test "arithmetic" do
      assert changes("def f(a, b), do: a + b", :arithmetic) == [{"a + b", "a - b", "-"}]
      assert changes("def f(a, b), do: a * b", :arithmetic) == [{"a * b", "a / b", "/"}]
      assert changes("def f(a), do: a * 1", :arithmetic) == []
      assert changes("def f(a), do: -a", :arithmetic) == [{"-a", "a", nil}]
      assert changes("def f, do: -0", :arithmetic) == []

      assert changes("def f(a, b), do: div(a, b)", :arithmetic) == [
               {"div(a, b)", "rem(a, b)", "rem"}
             ]

      assert changes("def f(a) when a + 1 > 2, do: a", :arithmetic) == [{"a + 1", "a - 1", "-"}]
    end

    test "arithmetic leaves an operator the module defines alone" do
      assert changes("def a + b, do: {a, b}\ndef f(a, b), do: a + b", :arithmetic) == []
    end

    test "operand_swap" do
      assert changes("def f(a, b), do: a - b", :operand_swap) == [{"a - b", "b - a", nil}]
      assert changes("def f(a), do: a - a", :operand_swap) == []
      assert changes("def f(a, b), do: a + b", :operand_swap) == []

      assert changes("def f(a, b), do: Date.diff(a, b)", :operand_swap) ==
               [{"Date.diff(a, b)", "Date.diff(b, a)", nil}]

      assert changes("def f(a, b), do: a |> MapSet.difference(b)", :operand_swap) ==
               [{"a |> MapSet.difference(b)", "b |> MapSet.difference(a)", nil}]
    end

    test "bitwise" do
      code = "import Bitwise\ndef f(a, b), do: {a &&& b, a <<< 2, a <<< 0, ~~~a, band(a, b)}"

      assert changes(code, :bitwise) == [
               {"a &&& b", "a ||| b", "|||"},
               {"a <<< 2", "a >>> 2", ">>>"},
               {"~~~a", "a", nil},
               {"band(a, b)", "bor(a, b)", "|||"}
             ]
    end

    test "relational, at runtime and in guards" do
      assert changes("def f(a) when a > 1, do: a == 2", :relational) == [
               {"a > 1", "a >= 1", ">="},
               {"a > 1", "a < 1", "<"},
               {"a == 2", "a != 2", "!="}
             ]

      assert changes("def f(a), do: a in [1]", :relational) == [{"a in [1]", "a not in [1]", nil}]
    end

    test "relational leaves a module's own in/2 alone" do
      code = """
      import Kernel, except: [in: 2]
      def a in b, do: {a, b}
      def f(a), do: a in [1]
      """

      assert Juggernaut.MutatorHelpers.compile(Juggernaut.MutatorHelpers.module(code)) == :ok
      assert changes(code, :relational) == []
    end

    test "strict_equality is one way" do
      assert changes("def f(a), do: {a === 1, a !== 2, a == 3}", :strict_equality) == [
               {"a === 1", "a == 1", "=="},
               {"a !== 2", "a != 2", "!="}
             ]
    end

    test "logical" do
      assert changes("def f(a, b), do: {a and b, a || b, not a, !b}", :logical) == [
               {"a and b", "a or b", "or"},
               {"a || b", "a && b", "&&"},
               {"not a", "a", nil},
               {"!b", "b", nil}
             ]
    end

    test "conditional" do
      assert changes("def f(a), do: a > 1", :conditional) == [
               {"a > 1", "true", "true"},
               {"a > 1", "false", "false"}
             ]

      assert changes("def f(a), do: g(a)", :conditional) == []
    end

    test "if_condition: non-boolean conditions only, never literals or bindings" do
      code = """
      def f(a) do
        if ok?(a), do: 1, else: 2
        if a > 1, do: 3
        if x = g(a), do: x
        cond do
          ready?(a) -> 4
          true -> 5
        end
      end
      """

      assert changes(code, :if_condition) == [
               {"ok?(a)", "true", nil},
               {"ok?(a)", "false", nil},
               {"ready?(a)", "true", nil},
               {"ready?(a)", "false", nil}
             ]
    end
  end

  describe "literal families" do
    test "integer, at runtime and in guards, never in patterns or timeout positions" do
      assert changes("def f, do: 5", :integer) == [
               {"5", "6", "succ"},
               {"5", "4", "pred"},
               {"5", "0", "zero"}
             ]

      assert changes("def f, do: 1", :integer) == [{"1", "2", "succ"}, {"1", "0", "zero"}]

      assert changes("def f(a) when a > 0, do: a", :integer) == [
               {"0", "1", "succ"},
               {"0", "-1", "pred"}
             ]

      assert changes("def f(1), do: :one", :integer) == []
      assert changes("def f, do: Process.sleep(100)", :integer) == []
      assert changes("def f(p), do: GenServer.call(p, :x, 5000)", :integer) == []
    end

    test "boolean" do
      assert changes("def f, do: true", :boolean) == [{"true", "false", "negate"}]
      assert changes("def f(true), do: 1", :boolean) == []
    end

    test "float" do
      assert changes("def f, do: 1.5", :float) == [
               {"1.5", "2.5", "succ"},
               {"1.5", "0.5", "pred"},
               {"1.5", "0.0", "zero"}
             ]
    end

    test "integer and float under a unary minus name the change to the written value" do
      # `-3` → `-4` lowers the value: pred. `-0.05` → `-(-0.95)` raises it: succ.
      assert changes("def f, do: -3", :integer) == [
               {"3", "4", "pred"},
               {"3", "2", "succ"},
               {"3", "0", "zero"}
             ]

      assert changes("def f(t \\\\ -0.05), do: t", :float) == [
               {"0.05", "1.05", "pred"},
               {"0.05", "(-0.95)", "succ"},
               {"0.05", "0.0", "zero"}
             ]

      assert changes("def f(x), do: x - 3", :integer) == [
               {"3", "4", "succ"},
               {"3", "2", "pred"},
               {"3", "0", "zero"}
             ]
    end

    test "string: empty and sentinel at runtime, sentinel only in patterns" do
      assert changes(~S|def f, do: "a"|, :string) == [
               {~S|"a"|, ~S|""|, "empty"},
               {~S|"a"|, ~S|"juggernaut"|, "sentinel"}
             ]

      assert changes(~S|def f("a" <> rest), do: rest|, :string) == [
               {~S|"a"|, ~S|"juggernaut"|, "sentinel"}
             ]

      assert changes(~S|def f, do: ""|, :string) == [{~S|""|, ~S|"juggernaut"|, "sentinel"}]

      assert changes(~S|def f(x), do: "a#{x}"|, :string) == [
               {~S|"a#{x}"|, ~S|""|, "empty"},
               {~S|"a#{x}"|, ~S|"juggernaut"|, "sentinel"}
             ]
    end

    test "string_sigil" do
      assert changes(~S|def f, do: ~s(a)|, :string_sigil) == [
               {"~s(a)", ~S|""|, "empty"},
               {"~s(a)", ~S|"juggernaut"|, "sentinel"}
             ]
    end

    test "charlist: a sigil gets both, a quoted charlist the sentinel" do
      assert changes(~S|def f, do: ~c"ab"|, :charlist) == [
               {~S|~c"ab"|, ~S|~c""|, "empty"},
               {~S|~c"ab"|, ~S|~c"juggernaut"|, "sentinel"}
             ]
    end

    test "word_list keeps modifiers and skips the empty list on the right of a guard in" do
      assert changes("def f, do: ~w(a b)a", :word_list) == [
               {"~w(a b)a", ~S|~w""a|, "empty"},
               {"~w(a b)a", ~S|~w"juggernaut"a|, "sentinel"}
             ]

      assert changes("def f(x) when x in ~w(a b)a, do: x", :word_list) == [
               {"~w(a b)a", ~S|~w"juggernaut"a|, "sentinel"}
             ]
    end

    test "atom: values, keyword keys and clause patterns, not heads or convention atoms" do
      code = """
      def f(:head) do
        case g() do
          :pat -> :value
          {:ok, x} -> [key: x]
        end
      end
      """

      assert changes(code, :atom) == [
               {":pat", ":juggernaut", nil},
               {":value", ":juggernaut", nil},
               {"key:", "juggernaut:", nil}
             ]

      assert changes("def f(p), do: GenServer.call(p, :x, :infinity)", :atom) == [
               {":x", ":juggernaut", nil}
             ]
    end

    test "atom: a key written with `=>` is a value, not a keyword key" do
      assert changes("def f(v), do: %{nil => v, :a => 1, b: 2}", :atom) == [
               {":a", ":juggernaut", nil},
               {"b:", "juggernaut:", nil}
             ]
    end

    test "convention, in values and patterns" do
      code = "def f({:ok, a}), do: {:error, a, :lt}"

      assert changes(code, :convention) == [
               {"{:ok, a}", "{:error, a}", nil},
               {"{:error, a, :lt}", "{:ok, a, :lt}", nil},
               {":lt", ":gt", nil}
             ]
    end

    test "list" do
      assert changes("def f(a, b), do: {a ++ b, [1]}", :list) == [
               {"a ++ b", "a -- b", "--"},
               {"[1]", "[]", "empty"}
             ]

      assert changes("def f(a) when a in [1, 2], do: a", :list) == []
    end

    # The clauses of a keyword form, `else: (_ -> nil)`, parse as a list of `->` clauses,
    # the shape of a list literal: emptied, they are no clauses, so the function, and
    # every mutant in it, failed to compile.
    test "list: never the clauses of a keyword-form with, case, cond, receive or try" do
      for code <- [
            "def f(x), do: with({:ok, a} <- x, do: a, else: (_ -> nil))",
            "def f(x), do: case(x, do: (1 -> :a; _ -> :b))",
            "def f(x), do: cond(do: (x -> 1; true -> 2))",
            "def f, do: receive(do: (x -> x), after: (100 -> nil))",
            "def f(x), do: try(do: x.(), rescue: (_ -> nil), catch: (_ -> nil))"
          ],
          do: assert(changes(code, :list) == [], code)

      assert changes("def f(x), do: with({:ok, a} <- x, do: [a], else: (_ -> [1]))", :list) == [
               {"[a]", "[]", "empty"},
               {"[1]", "[]", "empty"}
             ]
    end

    test "map: not updates, structs or patterns" do
      code = "def f(%{a: x} = m), do: {%{b: x}, %{m | a: 1}, %URI{host: x}}"
      assert changes(code, :map) == [{"%{b: x}", "%{}", nil}]
    end

    test "tuple: not in patterns" do
      assert changes("def f({a, b}), do: {a, b, 1}", :tuple) == [{"{a, b, 1}", "{}", nil}]
    end

    test "bitstring: constructors only" do
      assert changes(~S|def f(<<a, _::binary>>), do: {<<a, 1>>, "s#{a}"}|, :bitstring) == [
               {"<<a, 1>>", "<<>>", nil}
             ]
    end

    test "bitstring_spec" do
      assert changes("def f(a), do: <<a::utf8, a::utf16-little>>", :bitstring_spec) == [
               {"a::utf8", "a::utf16", nil},
               {"a::utf8", "a::utf32", nil},
               {"a::utf16-little", "a::utf8", nil},
               {"a::utf16-little", "a::utf32-little", nil},
               {"a::utf16-little", "a::utf16-big", nil}
             ]
    end

    test "regex" do
      assert changes("def f, do: ~r/^a+.$/i", :regex) == [
               {"~r/^a+.$/i", "~r//i", "pattern"},
               {"~r/^a+.$/i", "~r/juggernaut/i", "pattern"},
               {"~r/^a+.$/i", "~r/a+.$/i", "anchor"},
               {"~r/^a+.$/i", "~r/^a*.$/i", "quantifier"},
               {"~r/^a+.$/i", "~r/^a.$/i", "quantifier"},
               {"~r/^a+.$/i", "~r/^a+?.$/i", "laziness"},
               {"~r/^a+.$/i", "~r/^a+\\.$/i", "dot"},
               {"~r/^a+.$/i", "~r/^a+./i", "anchor"},
               {"~r/^a+.$/i", "~r/^a+.$/", "modifier"}
             ]
    end

    test "regex classes and alternation; invalid candidates are dropped" do
      assert changes(~S"def f, do: ~r/\d|[ab]/", :regex) == [
               {~S"~r/\d|[ab]/", "~r//", "pattern"},
               {~S"~r/\d|[ab]/", "~r/juggernaut/", "pattern"},
               {~S"~r/\d|[ab]/", ~S"~r/\D|[ab]/", "class"},
               {~S"~r/\d|[ab]/", ~S"~r/\d|[^ab]/", "class"},
               {~S"~r/\d|[ab]/", "~r/[ab]/", "alternation"},
               {~S"~r/\d|[ab]/", ~S"~r/\d/", "alternation"}
             ]
    end

    test "datetime" do
      assert changes("def f, do: {~D[2024-02-28], ~T[23:59:59]}", :datetime) == [
               {"~D[2024-02-28]", ~S|~D"2024-02-29"|, nil},
               {"~T[23:59:59]", ~S|~T"00:00:00"|, nil}
             ]

      assert changes("def f, do: ~D[9999-12-31]", :datetime) == [
               {"~D[9999-12-31]", ~S|~D"9999-12-30"|, nil}
             ]
    end

    test "alias: values, not call targets, struct names or rescue types" do
      code = """
      def f(x) do
        try do
          {Enum.map(x, & &1), %URI{}, MyMod}
        rescue
          ArgumentError -> x
        end
      end
      """

      assert changes(code, :alias) == [{"MyMod", "Juggernaut.Sentinel", nil}]
    end
  end

  describe "call families" do
    test "collection" do
      assert changes("def f(x), do: x |> Enum.filter(& &1) |> List.first()", :collection) == [
               {"Enum.filter(& &1)", "Enum.reject(& &1)", nil},
               {"List.first()", "List.last()", nil}
             ]
    end

    test "collection resolves aliases and ignores a shadowing alias" do
      assert changes("alias Foo.Enum\ndef f(x), do: Enum.filter(x, & &1)", :collection) == []

      assert changes("alias Enum, as: E\ndef f(x), do: E.sum(x)", :collection) == [
               {"E.sum(x)", "E.product(x)", nil}
             ]
    end

    test "collection_arity" do
      code = "def f(x), do: {Enum.sort(x, :desc), Enum.count(x, & &1), Enum.reverse(x)}"

      assert changes(code, :collection_arity) == [
               {"Enum.sort(x, :desc)", "Enum.reverse(x)", nil},
               {"Enum.count(x, & &1)", "Enum.count(x)", nil},
               {"Enum.reverse(x)", "Enum.sort(x)", nil}
             ]
    end

    test "string_call" do
      assert changes(
               ~S|def f(s), do: {String.upcase(s), String.equivalent?(s, "a")}|,
               :string_call
             ) == [
               {"String.upcase(s)", "String.downcase(s)", nil},
               {~S|String.equivalent?(s, "a")|, ~S|s == "a"|, nil}
             ]
    end

    test "string_byte" do
      assert changes("def f(s), do: {String.length(s), s |> String.length()}", :string_byte) == [
               {"String.length(s)", "byte_size(s)", nil},
               {"String.length()", "byte_size()", nil}
             ]
    end

    test "map_keyword" do
      assert changes("def f(m), do: Map.put(m, :a, 1)", :map_keyword) == [
               {"Map.put(m, :a, 1)", "Map.put_new(m, :a, 1)", nil},
               {"Map.put(m, :a, 1)", "Map.replace(m, :a, 1)", nil}
             ]
    end

    test "keyword_delete, map_set, period_boundary, temporal_order" do
      assert changes("def f(k), do: Keyword.delete(k, :a)", :keyword_delete) == [
               {"Keyword.delete(k, :a)", "Keyword.delete_first(k, :a)", nil}
             ]

      assert changes("def f(a, b), do: MapSet.union(a, b)", :map_set) == [
               {"MapSet.union(a, b)", "MapSet.intersection(a, b)", nil}
             ]

      assert changes("def f(d), do: Date.end_of_month(d)", :period_boundary) == [
               {"Date.end_of_month(d)", "Date.beginning_of_month(d)", nil}
             ]

      assert changes("def f(a, b), do: DateTime.before?(a, b)", :temporal_order) == [
               {"DateTime.before?(a, b)", "DateTime.after?(a, b)", nil}
             ]
    end

    test "call_removal, piped and direct; only abs in guards" do
      assert changes("def f(x), do: x |> Enum.sort() |> String.trim()", :call_removal) == [
               {"|> Enum.sort()", "", nil},
               {"|> String.trim()", "", nil}
             ]

      assert changes("def f(x) when abs(x) > 1, do: Map.drop(x, [:a])", :call_removal) == [
               {"abs(x)", "x", nil},
               {"Map.drop(x, [:a])", "x", nil}
             ]
    end

    test "default_drop, unless the argument is the default already" do
      assert changes(
               "def f(m), do: {Map.get(m, :a, 0), Map.get(m, :b, nil), Enum.join(m, \",\")}",
               :default_drop
             ) == [
               {"Map.get(m, :a, 0)", "Map.get(m, :a)", nil},
               {~S|Enum.join(m, ",")|, "Enum.join(m)", nil}
             ]
    end

    test "mode_swap" do
      assert changes("def f, do: System.monotonic_time(:millisecond)", :mode_swap) == [
               {"System.monotonic_time(:millisecond)", "System.monotonic_time(:second)", nil},
               {"System.monotonic_time(:millisecond)", "System.monotonic_time(:microsecond)", nil}
             ]

      assert changes("def f(x), do: Enum.sort(x, :asc)", :mode_swap) == [
               {"Enum.sort(x, :asc)", "Enum.sort(x, :desc)", nil}
             ]
    end

    test "numeric, math and integer_call" do
      assert changes("def f(a, b) when min(a, b) > 0, do: Float.ceil(a)", :numeric) == [
               {"min(a, b)", "max(a, b)", nil},
               {"Float.ceil(a)", "Float.floor(a)", nil}
             ]

      assert changes("def f(a), do: {:math.pi(), :math.log2(a)}", :math) == [
               {":math.pi()", "3.0", nil},
               {":math.log2(a)", ":math.log(a)", nil},
               {":math.log2(a)", ":math.log10(a)", nil}
             ]

      assert changes("require Integer\ndef f(a), do: Integer.mod(a, 2)", :integer_call) == [
               {"Integer.mod(a, 2)", "Integer.floor_div(a, 2)", nil}
             ]
    end
  end

  describe "function, pattern, clause and OTP families" do
    test "return_value by shape" do
      code = """
      def num(a), do: a + 1
      def str(a), do: a <> "x"
      def lst(a), do: a ++ [1]
      def any(a), do: g(a)
      def lit, do: 1
      def bool(a), do: a > 1
      """

      assert changes(code, :return_value) == [
               {"a + 1", "0", "empty"},
               {"a + 1", "1", "sentinel"},
               {~S|a <> "x"|, ~S|""|, "empty"},
               {~S|a <> "x"|, ~S|"juggernaut"|, "sentinel"},
               {"a ++ [1]", "[]", "empty"},
               {"a ++ [1]", "[:juggernaut]", "sentinel"},
               {"g(a)", "nil", "empty"},
               {"g(a)", ":juggernaut", "sentinel"}
             ]
    end

    test "return_value: each branch of a control form, not unit functions" do
      code = """
      def f(a) do
        case a do
          1 -> g(a)
          _ -> h(a)
        end
      end
      def unit(a) do
        if a, do: :ok, else: raise("no")
      end
      """

      assert changes(code, :return_value) == [
               {"g(a)", "nil", "empty"},
               {"g(a)", ":juggernaut", "sentinel"},
               {"h(a)", "nil", "empty"},
               {"h(a)", ":juggernaut", "sentinel"}
             ]
    end

    test "return_value keeps a unit function with @impl, and drops what atom already makes" do
      assert changes("@impl true\ndef handle(_a), do: :ok", :return_value) == [
               {":ok", "nil", "empty"},
               {":ok", ":juggernaut", "sentinel"}
             ]

      result = "def f, do: :foo" |> module() |> mutate(families: [:atom, :return_value])

      assert Enum.map(result.mutants, &{&1.operator, &1.replacement}) == [
               atom: ":juggernaut",
               return_value: "nil"
             ]
    end

    test "pattern_swap" do
      assert changes("def f({a, b}, [c, _d]), do: {a, b, c}", :pattern_swap) == [
               {"{a, b}", "{b, a}", nil}
             ]

      assert changes("def f(%{x: a, y: b}), do: {a, b}", :pattern_swap) == [
               {"%{x: a, y: b}", "%{x: b, y: a}", nil}
             ]
    end

    test "pattern_wildcard" do
      assert changes("def f(a, a), do: a", :pattern_wildcard) == [
               {"a", "_", nil},
               {"a", "_", nil}
             ]

      assert changes("def f(a, b), do: a = b", :pattern_wildcard) == []
    end

    test "rescue_type" do
      code = """
      def f(x) do
        try do
          g(x)
        rescue
          e in [ArgumentError, KeyError] -> e
          RuntimeError -> :rt
        end
      end
      """

      assert changes(code, :rescue_type) == [
               {"e in [ArgumentError, KeyError] -> e", "", nil},
               {"e in [ArgumentError, KeyError]", "e in ArgumentError", nil},
               {"e in [ArgumentError, KeyError]", "e in KeyError", nil},
               {"RuntimeError -> :rt", "", nil}
             ]
    end

    test "guard_drop, unless another family mutates inside the guard" do
      assert changes("def f(a) when is_list(a), do: a", :guard_drop) == [
               {"f(a) when is_list(a)", "f(a)", nil}
             ]

      result =
        "def f(a) when a > 1, do: a" |> module() |> mutate(families: [:relational, :guard_drop])

      assert Enum.map(result.mutants, & &1.operator) == [:relational, :relational]
    end

    test "clause_drop needs two body clauses and never drops a bodiless head" do
      code = "def f(a, b \\\\ 1)\ndef f(0, _b), do: 0\ndef f(a, b), do: a + b\ndef g(a), do: a"

      assert changes(code, :clause_drop) == [
               {"def f(0, _b), do: 0", "", nil},
               {"def f(a, b), do: a + b", "", nil}
             ]
    end

    test "genserver, in callbacks of a GenServer module only" do
      code = """
      use GenServer
      def handle_call(:get, _from, s), do: {:reply, s, s}
      def handle_cast(:stop, s), do: {:stop, :normal, s}
      def handle_info(_m, s), do: {:noreply, s}
      def other(s), do: {:reply, s, s}
      """

      assert changes(code, :genserver) == [
               {"{:reply, s, s}", "{:noreply, s}", nil},
               {"{:stop, :normal, s}", "{:noreply, s}", nil},
               {"{:noreply, s}", "{:stop, :normal, s}", nil}
             ]

      assert changes("def handle_info(_m, s), do: {:noreply, s}", :genserver) == []
    end
  end
end
