defmodule Juggernaut.Operators.Float do
  @moduledoc "A float literal `x` → `x + 1.0`, `x - 1.0` and `0.0` (Mutare `float`)."

  use Juggernaut.Operator,
    name: :float,
    positions: [:runtime, :guard],
    variants: ~w(zero succ pred)

  alias Juggernaut.Mutator.AST
  alias Juggernaut.Operators.Helpers

  @impl Juggernaut.Operator
  def mutate(node, ctx) do
    case AST.literal_value(node) do
      {:ok, value} when is_float(value) -> Helpers.numeric(value, 1.0, 0.0, ctx.negated?)
      _other -> []
    end
  end
end
