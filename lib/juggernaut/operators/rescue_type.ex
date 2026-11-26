defmodule Juggernaut.Operators.RescueType do
  @moduledoc """
  Narrows what a `rescue` catches (Mutare `rescue_type`): `e in [A, B]` → `e in A` and
  `e in B`, and one of several `rescue` clauses removed.
  """

  use Juggernaut.Operator, name: :rescue_type

  alias Juggernaut.Mutator.AST

  @impl Juggernaut.Operator
  def mutate({:->, _meta, [_args, _body]}, %{rescue?: true, fun_clauses: count}) when count >= 2,
    do: [{nil, {:__block__, [], []}}]

  def mutate({:in, meta, [var, types]}, %{rescue?: true}) do
    case AST.list_elements(types) do
      {:ok, [_, _ | _] = aliases} -> for type <- aliases, do: {nil, {:in, meta, [var, type]}}
      _other -> []
    end
  end

  def mutate(_node, _ctx), do: []
end
