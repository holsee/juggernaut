defmodule Juggernaut.Operators.Tuple do
  @moduledoc "A non-empty tuple literal → `{}` (Mutare `tuple`). Not in patterns."

  use Juggernaut.Operator, name: :tuple, positions: [:runtime, :guard]

  alias Juggernaut.Mutator.AST

  @impl Juggernaut.Operator
  def mutate(node, _ctx) do
    case AST.tuple_elements(node) do
      {:ok, [_ | _]} -> [{nil, {:{}, [], []}}]
      _other -> []
    end
  end
end
