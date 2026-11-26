defmodule Juggernaut.Operators.Boolean do
  @moduledoc "`true`↔`false` literals (Mutare `boolean`)."

  use Juggernaut.Operator, name: :boolean, positions: [:runtime, :guard], variants: ~w(negate)

  alias Juggernaut.Mutator.AST

  @impl Juggernaut.Operator
  def mutate(node, _ctx) do
    case AST.literal_value(node) do
      {:ok, value} when is_boolean(value) -> [{"negate", AST.literal(not value)}]
      _other -> []
    end
  end
end
