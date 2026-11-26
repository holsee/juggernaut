defmodule Juggernaut.Operators.List do
  @moduledoc """
  `++`↔`--`, and a non-empty list literal → `[]` (`empty`) (Mutare `list`). A charlist
  literal counts as a list. The collapse is not made on the right of `in` in a guard.
  """

  use Juggernaut.Operator,
    name: :list,
    positions: [:runtime, :guard],
    variants: ~w(++ -- empty)

  alias Juggernaut.Mutator.AST
  alias Juggernaut.Operators.Helpers

  @impl Juggernaut.Operator
  def mutate({op, _meta, [_left, _right]} = node, ctx) when op in [:++, :--],
    do: Helpers.swap(node, ctx, %{++: [:--], --: [:++]})

  def mutate(_node, %{in_rhs?: true}), do: []

  def mutate({:__block__, _meta, [[_ | _]]}, _ctx), do: [{"empty", AST.literal([])}]

  def mutate(_node, _ctx), do: []
end
