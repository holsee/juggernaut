defmodule Juggernaut.Schemata.SiteTest do
  @moduledoc """
  How each site is switched, asked of `Site.classify/2` itself: the tests that compile and
  switch metamutants (`unit_test.exs` and the like) are left out of Juggernaut's own
  mutation runs (test_helper.exs), so there these are what holds the rules.
  """
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Mutant
  alias Juggernaut.Schemata.Site
  alias Sourceror.Zipper

  # How a mutant of the first node of `clause` that reads `site` is switched. `opts`: the
  # mutant's fields, and `inner: true` for the literal inside its wrapper.
  defp kind(clause, site, opts \\ []) do
    {inner?, fields} = Keyword.pop(opts, :inner, false)
    node = Sourceror.parse_string!(clause)
    path = path(node, site) || flunk("#{inspect(site)} is not in #{clause}")
    path = if inner?, do: path ++ [0], else: path
    fields = Keyword.merge([path: path, original: site, replacement: "other()"], fields)
    Site.classify(struct!(%Mutant{id: "i", key: "k"}, fields), %{kind: :def, node: node})
  end

  defp path(node, site) do
    if Macro.to_string(plain(node)) == site, do: [], else: path_below(node, site)
  end

  defp path_below(node, site) do
    (Zipper.children(node) || [])
    |> Enum.with_index()
    |> Enum.find_value(fn {child, index} ->
      if path = path(child, site), do: [index | path]
    end)
  end

  # The node without Sourceror's literal wrappers, which `Macro.to_string/1` would print.
  defp plain(node) do
    Macro.prewalk(node, fn
      {:__block__, _meta, [literal]} -> literal
      other -> other
    end)
  end

  test "an expression in runtime position is inline" do
    assert kind("def f(x), do: g(x + 1)", "x + 1") == :inline
    assert kind("def f(x), do: g(x + 1)", "1") == :inline
    assert kind("def f(x), do: x + 1", "x + 1") == :inline
    assert kind("def f(x), do: [a: g(x)]", "g(x)") == :inline
  end

  test "a mutant in a macro, or whose clause is not in the file, is left out with the reason" do
    mutant = %Mutant{id: "i", key: "k", path: [1, 0, 1], original: "1", replacement: "2"}
    node = Sourceror.parse_string!("defmacro f, do: 1")

    for kind <- [:defmacro, :defmacrop] do
      assert Site.classify(mutant, %{kind: kind, node: node}) ==
               {:excluded,
                "a mutant in a macro body runs at compile time, so no run-time switch can " <>
                  "turn it on"}
    end

    for kind <- [:def, :defp],
        do: assert(Site.classify(mutant, %{kind: kind, node: node}) == :inline)

    assert Site.classify(mutant, nil) == {:excluded, "its function clause is not in the file"}
  end

  test "a pattern, a guard, a dropped clause and a path that leads nowhere are lifted" do
    clause = "def f(x), do: g(x + 1)"
    for position <- [:pattern, :guard], do: assert(kind(clause, "1", position: position) == :lift)
    assert kind(clause, "1", path: []) == :lift
    assert kind(clause, "1", path: [1, 0, 1, 9]) == :lift
  end

  test "text that is no expression on its own is lifted" do
    clause = "def f(x), do: g(x + 1)"
    # A removed stage, a bare keyword list, and text that does not parse.
    assert kind(clause, "x + 1", replacement: "") == :lift
    assert kind(clause, "x + 1", original: "a: 1") == :lift
    assert kind(clause, "x + 1", replacement: "a: 1") == :lift
    assert kind(clause, "x + 1", replacement: "x +") == :lift
  end

  test "an original that binds a variable is lifted, as a case branch would hide it" do
    assert kind("def f(x), do: g(y = x)", "y = x") == :lift
    assert kind("def f(x), do: g(h(y = x), y)", "h(y = x)") == :lift
    # What the mutant binds is read by nothing.
    assert kind("def f(x), do: g(x)", "g(x)", replacement: "y = x") == :inline
  end

  test "reading the text of a site prints no warning" do
    # The compiler warns of single quotes.
    {kind, warnings} =
      Code.with_diagnostics(fn ->
        kind("def f(x), do: g(x)", "g(x)", original: "g('a')", replacement: "g('b')")
      end)

    assert {kind, warnings} == {:inline, []}
  end

  test "the left side of a pipe is inline, a stage of it is lifted" do
    clause = "def f(x), do: g(x) |> h(2) |> k()"
    assert kind(clause, "g(x)") == :inline
    assert kind(clause, "g(x) |> h(2)") == :inline
    assert kind(clause, "h(2)") == :lift
    assert kind(clause, "k()") == :lift
    # An argument of a stage is an expression.
    assert kind(clause, "2") == :inline
  end

  test "the value of a match? is inline, its pattern is lifted, however deep" do
    clause = "def f(x), do: match?({1, [2]}, g(x))"
    assert kind(clause, "g(x)") == :inline
    for site <- ["{1, [2]}", "1", "[2]", "2"], do: assert(kind(clause, site) == :lift)
  end

  test "the parent of a literal is looked for past its wrapper" do
    assert kind("def f, do: {1, 2} |> g()", "{1, 2}", inner: true) == :inline
    assert kind("def f(x), do: x |> {1, 2}", "{1, 2}", inner: true) == :lift
    assert kind("def f(x), do: match?(x, {1, 2})", "{1, 2}", inner: true) == :inline
    assert kind("def f(x), do: for(y <- x, uniq: true, do: y)", "true", inner: true) == :lift
  end

  test "a comprehension's uniq: is lifted, its other options are inline" do
    clause = "def f(x), do: for(y <- x, uniq: true, into: g(x), do: h(y))"
    assert kind(clause, "true") == :lift
    assert kind(clause, "g(x)") == :inline
    assert kind(clause, "h(y)") == :inline
  end

  test "an operand a case cannot stand in for is lifted" do
    for {clause, site} <- [
          {"def f, do: &(&1 + 2)", "&1 + 2"},
          {"def f, do: g().name", "g()"},
          {"def f, do: @name", "name"},
          {"def f(x), do: <<x::size(8)>>", "size(8)"},
          {"def f(x), do: where(q, ^g(x))", "g(x)"},
          {"def f(x) when x > 1, do: x", "x > 1"},
          {"def f(x), do: unquote(g(x)).Name", "unquote(g(x))"},
          {"def f(x), do: unquote(g(x))", "g(x)"},
          {"def f(x), do: [unquote_splicing(g(x))]", "g(x)"},
          {"def f(x), do: quote(g(x), do: 1)", "g(x)"}
        ] do
      assert {clause, kind(clause, site)} == {clause, :lift}
    end

    # Deeper in such an operand it is an expression again.
    assert kind("def f, do: &(&1 + 2)", "2") == :inline
  end

  test "the head of a clause is lifted, however deep, and its body is inline" do
    for {clause, head, body} <- [
          {"def f(x), do: (case x do {1, _} -> g(x) end)", "1", "g(x)"},
          {"def f(x), do: (case x do y when y > 1 -> g(x) end)", "1", "g(x)"},
          {"def f, do: fn {1, _} -> g() end", "1", "g()"},
          {"def f, do: (receive do {1, _} -> g() end)", "1", "g()"},
          {"def f, do: (try do h() rescue e in [A, B] -> g(e) end)", "[A, B]", "g(e)"}
        ] do
      assert {clause, kind(clause, head), kind(clause, body)} == {clause, :lift, :inline}
    end
  end

  test "a cond condition is inline, but not a pattern inside it" do
    clause = "def f(x), do: (cond do g(x) > 1 -> h(x); true -> 2 end)"
    for site <- ["g(x) > 1", "1", "true", "h(x)"], do: assert(kind(clause, site) == :inline)

    clause = "def f(x), do: (cond do match?({1, _}, g(x)) -> 2 end)"
    assert kind(clause, "1") == :lift
    assert kind(clause, "g(x)") == :inline

    # Written with do: and parentheses, the clauses sit in a block of their own.
    clause = "def f(x), do: cond(do: (g(x) -> 1; true -> 2))"
    for site <- ["g(x)", "true"], do: assert(kind(clause, site) == :inline)

    # The body of a clause may hold a cond, and a cond a case.
    clause =
      "def f(x), do: (case x do 1 -> (cond do g(x) -> (case x do {3, _} -> 4 end) end) end)"

    for {site, kind} <- [{"1", :lift}, {"g(x)", :inline}, {"3", :lift}, {"4", :inline}],
        do: assert({site, kind(clause, site)} == {site, kind})
  end
end
