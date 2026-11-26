defmodule Juggernaut.Operators.Bitstring do
  @moduledoc """
  A non-empty bitstring constructor `<<...>>` → `<<>>` (Mutare `bitstring`). Not an
  interpolated string, not sigil contents, not in patterns.
  """

  use Juggernaut.Operator, name: :bitstring, positions: [:runtime, :guard]

  @impl Juggernaut.Operator
  def mutate({:<<>>, meta, [_ | _]}, _ctx) do
    if Keyword.has_key?(meta, :delimiter), do: [], else: [{nil, {:<<>>, [], []}}]
  end

  def mutate(_node, _ctx), do: []
end
