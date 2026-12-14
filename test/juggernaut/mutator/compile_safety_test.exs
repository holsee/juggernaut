defmodule Juggernaut.Mutator.CompileSafetyTest do
  @moduledoc """
  Mutants that once did not compile (HOL-382), reported from `for` comprehensions: a
  `for` option key renamed, a filter that binds a variable replaced whole, and a `rescue`
  clause turned into a comparison. Each repro is compiled with every mutant in place.
  """

  # Compiling switches the compiler's module-conflict option, which is global.
  use Juggernaut.UnitCase, async: false

  import Juggernaut.MutatorHelpers

  defp failures(code) do
    for {m, errors} <- code |> module() |> compile_failures(),
        do: {m.operator, m.original, m.replacement, errors}
  end

  defp offered(code) do
    for m <- (code |> module() |> mutate()).mutants, do: {m.operator, m.original, m.replacement}
  end

  describe "for options" do
    test "the reporters' repros compile with every mutant in place" do
      for code <- [
            "def sum(xs), do: for(x <- xs, reduce: 0, do: (acc -> acc + x))",
            "def u(xs), do: for(x <- xs, uniq: true, do: x)",
            "def i(xs), do: for(x <- xs, into: %{}, do: {x, x})",
            "def c(es, m), do: for(e <- es, (c = Map.get(m, e, 0)) < 3, do: {e, c})"
          ] do
        assert failures(code) == [], code
      end
    end

    test "a do block's option keys are never renamed; their values stay mutable" do
      code = """
      def r(xs) do
        for x <- xs, reduce: 0 do
          acc -> acc + x
        end
      end

      def u(xs) do
        for x <- xs, uniq: true do
          x
        end
      end

      def i(xs) do
        for x <- xs, into: %{} do
          {x, x}
        end
      end
      """

      assert failures(code) == []
      mutants = offered(code)
      refute Enum.any?(mutants, fn {_op, original, _r} -> original in ~w(reduce: uniq: into:) end)
      assert {:integer, "0", "1"} in mutants
      assert {:boolean, "true", "false"} in mutants
    end

    test "a keyword list that is not a for's options keeps its keys as sites" do
      code = "def k(xs), do: for(x <- xs, do: Keyword.get(x, :a, b: 1))"
      assert {:atom, "b:", "juggernaut:"} in offered(code)
    end

    test "a list that is a filter, not options, is walked as a list" do
      code = "def l(xs) do\n  for x <- xs, [x] do\n    x\n  end\nend"
      assert {:list, "[x]", "[]"} in offered(code)
    end

    test "options written as a list in brackets are options too" do
      code = "def b(xs) do\n  for x <- xs, [uniq: true] do\n    x\n  end\nend"

      assert failures(code) == []
      refute Enum.any?(offered(code), &match?({_operator, "uniq:", _replacement}, &1))
      assert {:boolean, "true", "false"} in offered(code)
    end

    test "a list of a value and a keyword pair is a filter: its key is still a site" do
      code = "def m(xs) do\n  for x <- xs, [x, a: 1] do\n    x\n  end\nend"
      mutants = offered(code)

      assert {:atom, "a:", "juggernaut:"} in mutants
      assert {:list, "[x, a: 1]", "[]"} in mutants
    end

    test "only the last clause before the do block is options; an earlier one is a filter" do
      code = """
      def f(xs), do: for(x <- xs, [a: 1], y <- [x], do: y)

      def g(xs) do
        for x <- xs, [uniq: true], y <- [x] do
          y
        end
      end
      """

      assert failures(code) == []
      mutants = offered(code)
      assert {:atom, "a:", "juggernaut:"} in mutants
      assert {:list, "[a: 1]", "[]"} in mutants
      assert {:atom, "uniq:", "juggernaut:"} in mutants
      assert {:list, "[uniq: true]", "[]"} in mutants
    end

    test "options written as tuples are options: their keys and pairs stay whole" do
      code = """
      def t(xs) do
        for x <- xs, [{:uniq, true}] do
          x
        end
      end
      """

      assert failures(code) == []
      mutants = offered(code)
      refute Enum.any?(mutants, &match?({_operator, ":uniq", _replacement}, &1))
      refute Enum.any?(mutants, &match?({_operator, "{:uniq, true}", _replacement}, &1))
      assert {:boolean, "true", "false"} in mutants
    end
  end

  describe "bindings that never leave their scope" do
    test "a match inside a fn never reaches the clause: the call is still replaced" do
      code = """
      def spanned(state) do
        meta = %{id: 1}

        span(meta, fn ->
          state = %{state | id: 2}
          {state, meta}
        end)
      end

      def lift(pending, kind) do
        _ = kind

        Enum.map(pending, fn {m, kind} = item ->
          if kind == :inline, do: {m, :lift}, else: item
        end)
      end

      def total(xs, acc) do
        Enum.reduce(xs, acc, fn x, acc ->
          acc = acc + x
          acc
        end)
      end

      defp span(_meta, fun), do: fun.()
      """

      assert failures(code) == []
      mutants = offered(code)

      for start <- ["span(meta, fn ->", "Enum.map(pending, fn", "Enum.reduce(xs, acc, fn"] do
        assert Enum.any?(mutants, &match?({:return_value, ^start <> _, "nil"}, &1)), start
      end
    end

    test "a match inside a fn or a quote is not counted among a node's bindings" do
      # `binary` here is a segment type, which Scope reads as a name to err toward unbound:
      # counting the match inside would drop the call's mutants for a read that is none.
      code = """
      def mapped(s, xs) do
        _ = <<s::binary>>

        Enum.map(xs, fn x ->
          binary = x
          binary
        end)
      end

      def quoted(s) do
        _ = <<s::binary>>
        Macro.to_string(quote(do: binary = 1))
      end
      """

      assert failures(code) == []
      mutants = offered(code)

      for start <- ["Enum.map(xs, fn", "Macro.to_string(quote"] do
        assert Enum.any?(mutants, &match?({:return_value, ^start <> _, "nil"}, &1)), start
      end
    end

    test "a bitstring segment's type is no binding of the match" do
      # Req's read_netrc/1 (utils.ex:606): `binary` is a type, not a name the match binds,
      # so the clause can be dropped although `binary` is nowhere bound. Each mutant here
      # drops such a match, and needs the `pattern_vars/1` half of the fix (Mutator).
      code = """
      defp read_netrc(path) when is_binary(path), do: File.read(path)

      defp read_netrc(pid) when is_pid(pid) do
        <<content::binary>> = IO.read(pid, :eof)
        {:ok, content}
      end

      def length_of(x), do: String.length(<<content::binary-size(2), _rest::binary>> = x)

      def cond_only(x), do: if((<<_, _::binary>> = x) != "", do: 1, else: 0)
      """

      assert failures(code) == []
      mutants = offered(code)

      assert Enum.any?(mutants, &match?({:clause_drop, "defp read_netrc(pid)" <> _, _}, &1))
      length = "String.length(<<content::binary-size(2), _rest::binary>> = x)"
      assert {:return_value, length, "nil"} in mutants
      assert {:conditional, ~S|(<<_, _::binary>> = x) != ""|, "true"} in mutants
    end

    test "a multi-segment bitstring generator binds every segment for its body" do
      # `return_value` is offered only on a return path, so each `for` is inside the call
      # returned. Each body rebinds a segment, which needs the generator half (Scope).
      code = """
      def pixels(bin) do
        Enum.reverse(
          for <<r::8, g::8, b::8 <- bin>> do
            r = div(r, 2)
            {r, g, b}
          end
        )
      end

      def total(bin) do
        Enum.sum(
          for <<hi::4, lo::4 <- bin>> do
            hi = hi * 10
            hi + lo
          end
        )
      end

      def sized(bin) do
        Enum.to_list(
          for <<n::8, v::size(n) <- bin>> do
            n = n + v
            n
          end
        )
      end
      """

      assert failures(code) == []
      mutants = offered(code)

      for start <- ["Enum.reverse(", "Enum.sum(", "Enum.to_list("] do
        assert Enum.any?(mutants, &match?({:return_value, ^start <> _, "nil"}, &1)), start
      end
    end

    test "a match inside a clause never reaches the clause around it" do
      # A call whose block is clauses, as Jason's `bytecase`: the call is a return value.
      code = """
      defmacrop dispatch(value, do: clauses),
        do: quote(do: case(unquote(value), do: unquote(clauses)))

      def pop(data, stack) do
        dispatch data do
          :close ->
            [acc | stack] = stack
            {acc, stack}

          _other ->
            stack
        end
      end
      """

      assert failures(code) == []

      assert Enum.any?(
               offered(code),
               &match?({:return_value, "dispatch data do" <> _, "nil"}, &1)
             )
    end

    test "a condition is replaced whole when no later read needs its binding" do
      code = """
      def shadow_fn(xs, m) do
        a = for x <- xs, (c = Map.get(m, x, 0)) < 3, do: x
        b = Enum.map(xs, fn c -> c * 2 end)
        {a, b}
      end

      def shadow_param(c, x) do
        if (c = x + 1) > 2, do: :big, else: c
      end

      def rebind(x) do
        r = if (c = x * 2) > 4, do: :a, else: :b
        c = 0
        {r, c}
      end

      def case_rebind(x, y) do
        r = if (v = x + 1) > 2, do: :a, else: :b

        case y do
          v -> {r, v}
        end
      end

      def nested_for(xs, m) do
        a = for x <- xs, (c = Map.get(m, x, 0)) < 3, do: x
        b = for c <- xs, do: c
        {a, b}
      end

      def cond_shadow(x) do
        cond do
          (w = x - 1) > 0 -> :pos
          true -> (fn w -> w end).(x)
        end
      end

      def fn_scope(xs, y) do
        if Enum.any?(xs, fn x -> (y = x * 2) > 1 end), do: y, else: 0
      end
      """

      mutants = offered(code)

      for condition <- [
            "(c = Map.get(m, x, 0)) < 3",
            "(c = x + 1) > 2",
            "(c = x * 2) > 4",
            "(v = x + 1) > 2",
            "(w = x - 1) > 0",
            "(y = x * 2) > 1"
          ],
          replacement <- ["true", "false"] do
        assert {:conditional, condition, replacement} in mutants, "#{condition} -> #{replacement}"
      end

      any = "Enum.any?(xs, fn x -> (y = x * 2) > 1 end)"
      assert {:if_condition, any, "true"} in mutants
      assert {:if_condition, any, "false"} in mutants

      # Last, as it compiles every mutant: a check above that fails ends the test at once.
      assert failures(code) == []
    end

    test "a later read that needs the binding still keeps the condition whole" do
      code = """
      def later_pin(x, y) do
        r = if (c = x + 1) > 2, do: :a, else: :b
        match?(^c, y) and r == :a
      end

      def later_guard(x, y) do
        _ = if (c = x + 1) > 2, do: :a, else: :b

        case y do
          z when z > c -> z
          z -> -z
        end
      end

      def underscored(x), do: if((_y = x) > 1, do: _y, else: 0)

      def later_size(x, bin) do
        r = if (n = x + 1) > 2, do: :a, else: :b
        <<_skip::size(n), rest::binary>> = bin
        {r, rest}
      end

      def mapped(xs, x), do: if((<<h, _::binary>> = x) != "", do: xs, else: [h])

      def with_bind(a) do
        with {:ok, b} <- a, (c = b * 2) > 1 do
          c
        end
      end
      """

      mutants = offered(code)

      for condition <- [
            "(c = x + 1) > 2",
            "(_y = x) > 1",
            "(c = b * 2) > 1",
            "(n = x + 1) > 2",
            ~S|(<<h, _::binary>> = x) != ""|
          ] do
        refute Enum.any?(mutants, &match?({:conditional, ^condition, _}, &1)), condition
      end

      # Last, as it compiles every mutant: a check above that fails ends the test at once.
      assert failures(code) == []
    end
  end

  describe "conditions that bind" do
    test "a filter whose match binds a variable used later is not replaced whole" do
      code = "def c(es, m), do: for(e <- es, (c = Map.get(m, e, 0)) < 3, do: {e, c})"
      mutants = offered(code)

      refute Enum.any?(mutants, &match?({:conditional, "(c = Map.get(m, e, 0)) < 3", _}, &1))
      # The comparison itself is still mutated, keeping the match.
      assert {:relational, "(c = Map.get(m, e, 0)) < 3", "(c = Map.get(m, e, 0)) <= 3"} in mutants
    end

    test "nor is any condition: if, unless, cond, with, and a connective's operand" do
      code = """
      def a(x, y), do: if((z = x + 1) > 2 and y, do: z, else: 0)
      def b(x), do: unless((w = x * 2) < 1, do: w, else: 1)
      def c(x), do: cond(do: ((v = x - 1) > 0 -> v; true -> 0))
      def d(a), do: with({:ok, b} <- a, (c = b * 2) > 1, do: c)
      def e(xs), do: for(x <- xs, (y = x * 2) > 1 and y < 10, do: y)
      """

      assert failures(code) == []
    end

    test "a condition whose binding is used nowhere else is still replaced" do
      code = "def f(x), do: if((y = x + 1) > 2 and y < 9, do: 1, else: 0)"
      mutants = offered(code)

      assert {:conditional, "(y = x + 1) > 2 and y < 9", "true"} in mutants
      refute {:conditional, "(y = x + 1) > 2", "true"} in mutants
    end

    test "one binding used later is enough to keep a condition whole" do
      code = "def f(x, y), do: if((a = x) > (b = y), do: a, else: 0)"

      assert failures(code) == []
      refute Enum.any?(offered(code), &match?({:conditional, "(a = x) > (b = y)", _}, &1))
    end

    test "a pinned variable, `_` and a call of the same name are not bindings used later" do
      code = """
      def p(k, x), do: if((^k = x) == k, do: 1, else: 0)
      def u({_, x}), do: if((_ = x) > 0, do: 1, else: 0)
      def c(x), do: {if((c = x + 1) > 2 and c < 9, do: 1, else: 0), c()}
      def c, do: 0
      """

      mutants = offered(code)
      assert failures(code) == []
      assert {:conditional, "(^k = x) == k", "true"} in mutants
      assert {:conditional, "(_ = x) > 0", "true"} in mutants
      assert {:conditional, "(c = x + 1) > 2 and c < 9", "true"} in mutants
    end
  end

  describe "rescue clauses" do
    test "a rescue clause's `var in Alias` is not a comparison" do
      code = """
      def t(f) do
        f.()
      rescue
        e in [ArgumentError, KeyError] -> e
        e in RuntimeError -> e
      end
      """

      assert failures(code) == []
      mutants = offered(code)
      refute Enum.any?(mutants, &match?({op, "e in " <> _, _} when op != :rescue_type, &1))
      assert {:rescue_type, "e in [ArgumentError, KeyError]", "e in ArgumentError"} in mutants
    end
  end
end
