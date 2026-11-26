defmodule Juggernaut.Operators.Map do
  @moduledoc """
  A non-empty map literal → `%{}` (Mutare `map`). Not a map update (`%{m | k: v}`), not
  a struct's fields, not in a pattern or on the right of `in`.
  """

  use Juggernaut.Operator, name: :map, positions: [:runtime, :guard]

  @impl Juggernaut.Operator
  def mutate(_node, %{in_rhs?: true}), do: []
  def mutate({:%{}, _meta, [{:|, _m, _args}]}, _ctx), do: []
  def mutate({:%{}, meta, [_ | _]}, _ctx), do: [{nil, {:%{}, meta, []}}]
  def mutate(_node, _ctx), do: []
end
