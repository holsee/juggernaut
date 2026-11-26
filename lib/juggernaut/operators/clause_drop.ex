defmodule Juggernaut.Operators.ClauseDrop do
  @moduledoc """
  Removes one body-bearing clause of a `def` or `defp` that has at least two (Mutare
  `clause_drop`), so its inputs fall through to a later clause. A bodiless head is never
  removed.
  """

  use Juggernaut.Operator, name: :clause_drop

  @impl Juggernaut.Operator
  def mutate({kind, _meta, [_head, [_ | _]]}, %{fun_clauses: count, function: {_name, _arity}})
      when kind in [:def, :defp] and count >= 2,
      do: [{nil, {:__block__, [], []}}]

  def mutate(_node, _ctx), do: []
end
