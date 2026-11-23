defmodule Juggernaut.Operators.Relational do
  @moduledoc """
  Comparison boundaries and reversals (Mutare `relational`): `>`→`>=`,`<`;
  `>=`→`>`,`<=`; `<`→`<=`,`>`; `<=`→`<`,`>=`; `==`↔`!=`; `===`↔`!==`; `in`→`not in`.
  Variants name the new operator (`in`→`not in` has none).
  """

  use Juggernaut.Operator,
    name: :relational,
    positions: [:runtime, :guard],
    variants: ~w(> >= < <= == != === !==)

  alias Juggernaut.Operators.Helpers

  @swaps %{
    >: [:>=, :<],
    >=: [:>, :<=],
    <: [:<=, :>],
    <=: [:<, :>=],
    ==: [:!=],
    !=: [:==],
    ===: [:!==],
    !==: [:===]
  }

  @impl Juggernaut.Operator
  def mutate({:in, meta, [left, right]}, ctx) do
    if Helpers.kernel_op?(:in, 2, ctx),
      do: [{nil, {:not, [], [{:in, meta, [left, right]}]}}],
      else: []
  end

  def mutate(node, ctx), do: Helpers.swap(node, ctx, @swaps)
end
