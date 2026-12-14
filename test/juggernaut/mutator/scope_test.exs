defmodule Juggernaut.Mutator.ScopeTest do
  @moduledoc """
  `Scope.reads_unbound?/2` (HOL-382): whether a function clause reads a variable none of
  whose bindings is in scope, by Elixir's scoping rules. Each form is checked both ways:
  a read the clause makes unbound, and one a binding in scope covers.
  """

  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Mutator.Scope

  defp reads?(code, name \\ :x),
    do: code |> Sourceror.parse_string!() |> Scope.reads_unbound?(MapSet.new([name]))

  test "a variable is read unbound unless a parameter or a match binds it" do
    assert reads?("def f, do: x")
    assert reads?("def f(), do: x")
    refute reads?("def f(x), do: x")
    refute reads?("def f({:ok, [x]}), do: x")
    refute reads?("def f(x, y), do: {x, y}")
    assert reads?("def f(y) when y > x, do: y")
    refute reads?("def f(x) when x > 0, do: x")
    refute reads?("def f(a) do\n  x = a\n  x\nend")
    assert reads?("def f(a) do\n  x = x + a\n  x\nend")
    refute reads?("def f(x)")
  end

  test "a default is read with none of the parameters in scope" do
    assert reads?("def f(y \\\\ x), do: y")
    assert reads?("def f(x, y \\\\ x), do: y")
    refute reads?("def f(x \\\\ 1), do: x")
    refute reads?("def f(a, y \\\\ 1), do: {a, y}", :a)
  end

  test "what is no clause reads nothing" do
    refute Scope.reads_unbound?({:__block__, [], []}, MapSet.new([:x]))
    refute Scope.reads_unbound?(nil, MapSet.new([:x]))
  end

  test "a pin is a read, of a binding in scope or not; a module attribute binds nothing" do
    assert reads?("def f(y) do\n  ^x = y\nend")
    refute reads?("def f(y) do\n  ^y = 1\n  y\nend", :y)
    assert reads?("def f(@x), do: x")
    assert reads?("def f(y) do\n  _ = y\n  _x = 1\n  x\nend")
  end

  test "a fn clause keeps its bindings, and sees the ones around it" do
    refute reads?("def f, do: fn x -> x end")
    assert reads?("def f do\n  fn y -> y end\n  y\nend", :y)
    assert reads?("def f, do: fn -> x end")
    refute reads?("def f(x), do: fn -> x end")
    assert reads?("def f, do: fn y when y > x -> y end")
    refute reads?("def f, do: fn y, x when y > x -> x end")
    refute reads?("def f do\n  fn y ->\n    x = y\n    x\n  end\nend")
  end

  test "quote reads only what it unquotes" do
    refute reads?("def f, do: quote(do: x)")
    assert reads?("def f, do: quote(do: unquote(x))")
    refute reads?("def f, do: quote(do: g(x))")
    assert reads?("def f, do: quote(do: [unquote_splicing(x)])")
    refute reads?("def f(x), do: quote(do: unquote(x))")
  end

  test "a module attribute and a capture by name read nothing; a capture's body does" do
    refute reads?("def f, do: @x")
    refute reads?("def f, do: &x/1")
    assert reads?("def f, do: &x.g/1")
    assert reads?("def f, do: &(&1 + x)")
  end

  test "match? binds nothing for what follows, and reads its pin and value" do
    assert reads?("def f(y) do\n  match?(x, y)\n  x\nend")
    assert reads?("def f(y), do: match?(^x, y)")
    assert reads?("def f, do: match?(1, x)")
    refute reads?("def f(y), do: match?({x, _} when x > 0, y)")
  end

  test "a cond clause's condition is read, and binds for its own body alone" do
    assert reads?("def f do\n  cond do\n    x > 0 -> 1\n    true -> 0\n  end\nend")
    refute reads?("def f(a) do\n  cond do\n    (x = a) > 0 -> x\n    true -> 0\n  end\nend")
    assert reads?("def f(a) do\n  cond do\n    (x = a) > 0 -> 1\n    true -> x\n  end\nend")
    # No clause at all, which Elixir refuses: the block is read as the expression it is.
    assert reads?("def f, do: cond(do: x)")
  end

  test "receive: a clause's pattern binds for its body; after's timeout is read" do
    refute reads?("def f do\n  receive do\n    x -> x\n  end\nend")
    assert reads?("def f do\n  receive do\n    _ -> 1\n  after\n    x -> :ok\n  end\nend")
    assert reads?("def f do\n  receive do\n  after\n    0 -> x\n  end\nend")
  end

  test "for and with: generators bind for what follows; nothing leaves the form" do
    refute reads?("def f(xs), do: for(x <- xs, do: x)")
    assert reads?("def f, do: for(y <- x, do: y)")
    refute reads?("def f(xs, x), do: for(y <- xs, do: {x, y})")
    refute reads?("def f(s), do: for(<<x <- s>>, do: x)")
    refute reads?("def f(s, x), do: for(<<y <- s>>, do: {x, y})")
    refute reads?("def f(s), do: for(<<x::8, y::8 <- s>>, do: {x, y})")
    refute reads?("def f(s), do: for(<<n::8, y::size(n) <- s>>, do: y)", :n)
    assert reads?("def f(s), do: for(<<y::8, z::size(x) <- s>>, do: {y, z})")
    assert reads?("def f, do: for(<<y::8, z::8 <- x>>, do: {y, z})")
    assert reads?("def f(s) do\n  for <<x::8, y::8 <- s>>, do: y\n  x\nend")
    assert reads?("def f(s), do: for(<<y::8, z::8>> <- s, <<x>>, do: {y, z})")
    assert reads?("def f(xs) do\n  for x <- xs, do: x\n  x\nend")
    refute reads?("def f(xs), do: for(y <- xs, (x = y) > 0, do: x)")
    assert reads?("def f(xs), do: for(y <- xs, into: x, do: y)")
    assert reads?("def f(xs), do: for(x <- xs, into: x, do: 1)")
    refute reads?("def f(a) do\n  with {:ok, x} <- a do\n    x\n  end\nend")
    assert reads?("def f(a) do\n  with {:ok, x} <- a do\n    1\n  else\n    _ -> x\n  end\nend")
    refute reads?("def f(a) do\n  with {:ok, b} <- a do\n    b\n  else\n    x -> x\n  end\nend")
  end

  test "a case, if or try block keeps its bindings; its subject's pass on" do
    refute reads?("def f(a) do\n  case a do\n    x -> x\n  end\nend")
    assert reads?("def f(a) do\n  case a do\n    y -> y\n  end\n\n  y\nend", :y)
    refute reads?("def f(a) do\n  if (x = a) > 0, do: 1\n  x\nend")
    assert reads?("def f(a) do\n  if a, do: (x = 1)\n  x\nend")
    assert reads?("def f do\n  try do\n    1\n  rescue\n    _ -> x\n  end\nend")
  end

  test "a keyword list is blocks only when every key is a block's" do
    refute reads?("def f, do: g(a: (x = 1), b: x)")
    refute reads?("def f, do: g(do: (x = 1), b: x)")
    assert reads?("def f, do: g([1, a: x])")
    assert reads?(~S|def f, do: g("a#{x}": 1)|)
  end

  test "calls, tuples, lists and bitstrings read their parts, in order" do
    assert reads?("def f, do: Mod.g(x)")
    assert reads?("def f, do: x.(1)")
    assert reads?("def f, do: {x, 1}")
    refute reads?("def f, do: {x = 1, x}")
    assert reads?("def f, do: {1, 2, x}")
    assert reads?("def f, do: [1, x]")
    refute reads?("def f(x), do: [1, 2, x]")
    refute reads?("def f, do: [1, :x, \"x\"]")
    assert reads?("def f, do: <<1::size(x)>>")
    assert reads?("def f(<<y::size(x)>>), do: y")
    refute reads?("def f(<<x::8, y::size(x)>>), do: y")
    refute reads?("def f(<<x::8>>), do: x")
  end

  test "replace puts a node at a path of the clause and leaves the rest" do
    clause = Sourceror.parse_string!("def f(a), do: g(a, 1)")
    {:def, _meta, [_head, [{_do, call}]]} = clause
    assert Sourceror.to_string(call) == "g(a, 1)"

    at = &Sourceror.to_string(Scope.replace(clause, &1, {:x, [], nil}))
    assert at.([0]) == "def x, do: g(a, 1)"
    assert at.([1, 0, 1]) == "def f(a), do: x"
    assert at.([1, 0, 1, 1]) == "def f(a), do: g(a, x)"
    assert at.([]) == "x"
  end
end
