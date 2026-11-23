defmodule Juggernaut.Operators.Arithmetic do
  @moduledoc """
  `+`↔`-`, `*`↔`/`, `div`↔`rem`, and unary `-x`→`x` (Mutare `arithmetic`).

  `-0` is left alone, and so are `a * 1` and `a / 1`, whose swap is equivalent.
  Variants name the new operator.
  """

  use Juggernaut.Operator,
    name: :arithmetic,
    positions: [:runtime, :guard],
    variants: ~w(+ - * / div rem)

  alias Juggernaut.Mutator.AST
  alias Juggernaut.Mutator.Calls
  alias Juggernaut.Operators.Helpers

  @swaps %{+: [:-], -: [:+], *: [:/], /: [:*]}
  @calls %{div: :rem, rem: :div}

  @impl Juggernaut.Operator
  def mutate({:-, _meta, [operand]}, ctx), do: negation(operand, ctx)
  def mutate({op, _meta, [_l, _r]} = node, ctx) when is_map_key(@swaps, op), do: binary(node, ctx)

  def mutate({fun, _meta, [_a, _b]} = node, ctx) when is_map_key(@calls, fun),
    do: division(node, ctx)

  def mutate(_node, _ctx), do: []

  defp negation(operand, ctx) do
    if Helpers.kernel_op?(:-, 1, ctx) and AST.literal_value(operand) != {:ok, 0},
      do: [{nil, operand}],
      else: []
  end

  # `a * 1` and `a / 1` are equal, so their swap is not made.
  defp binary({op, _meta, [_left, right]} = node, ctx) do
    if op in [:*, :/] and AST.literal_value(right) == {:ok, 1},
      do: [],
      else: Helpers.swap(node, ctx, @swaps)
  end

  defp division({fun, meta, args} = node, ctx) do
    case Calls.resolve(node, ctx) do
      {:ok, %{module: Kernel, form: :local}} ->
        new = Map.fetch!(@calls, fun)
        [{Atom.to_string(new), {new, meta, args}}]

      _other ->
        []
    end
  end
end
