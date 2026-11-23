defmodule Juggernaut.Operators.Logical do
  @moduledoc """
  `and`↔`or`, `&&`↔`||`, `not x`→`x` and `!x`→`x` (Mutare `logical`).
  """

  use Juggernaut.Operator,
    name: :logical,
    positions: [:runtime, :guard],
    variants: ~w(and or && ||)

  alias Juggernaut.Operators.Helpers

  @swaps %{and: [:or], or: [:and], &&: [:||], ||: [:&&]}

  @impl Juggernaut.Operator
  def mutate({op, _meta, [operand]}, ctx) when op in [:not, :!] do
    if Helpers.kernel_op?(op, 1, ctx), do: [{nil, operand}], else: []
  end

  def mutate(node, ctx), do: Helpers.swap(node, ctx, @swaps)
end
