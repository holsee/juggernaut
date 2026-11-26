defmodule Juggernaut.Operators.Integer do
  @moduledoc """
  An integer literal `n` → `n + 1`, `n - 1` and `0`, without duplicates (Mutare
  `integer`). Timeout and duration arguments of known calls are left alone.
  """

  use Juggernaut.Operator,
    name: :integer,
    positions: [:runtime, :guard],
    variants: ~w(zero succ pred)

  alias Juggernaut.Mutator.AST
  alias Juggernaut.Operators.Helpers

  @impl Juggernaut.Operator
  def mutate(_node, %{timeout?: true}), do: []

  def mutate(node, ctx) do
    case AST.literal_value(node) do
      {:ok, value} when is_integer(value) -> Helpers.numeric(value, 1, 0, ctx.negated?)
      _other -> []
    end
  end
end
