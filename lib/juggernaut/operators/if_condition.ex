defmodule Juggernaut.Operators.IfCondition do
  @moduledoc """
  The condition of an `if`, `unless` or `cond` clause → `true` and `false` (Mutare
  `if_condition`).

  Boolean operators are left to `conditional`; literal conditions (a `cond`'s final
  `true`) and conditions that bind a variable are left alone, since replacing a binding
  would leave the variable unbound (Mutare hoists such a binding; Juggernaut skips it).
  """

  use Juggernaut.Operator, name: :if_condition

  alias Juggernaut.Mutator.AST
  alias Juggernaut.Operators.Conditional

  @impl Juggernaut.Operator
  def mutate(node, %{condition?: true} = ctx) do
    if Conditional.boolean?(node, ctx) or AST.literal_value(node) != :error or binds?(node),
      do: [],
      else: [{nil, AST.literal(true)}, {nil, AST.literal(false)}]
  end

  def mutate(_node, _ctx), do: []

  defp binds?({:=, _meta, [_left, _right]}), do: true
  defp binds?(_node), do: false
end
