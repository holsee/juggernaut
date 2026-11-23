defmodule Juggernaut.Operators.IntegerCall do
  @moduledoc """
  `Integer.mod`↔`Integer.floor_div` and `Integer.is_even`↔`Integer.is_odd` (Mutare
  `integer_call`). Also in guards.
  """

  use Juggernaut.Operator, name: :integer_call, positions: [:runtime, :guard]

  alias Juggernaut.Operators.Helpers

  @table Helpers.pairs([{[Integer], [mod: :floor_div, is_even: :is_odd]}])

  @impl Juggernaut.Operator
  def mutate(node, ctx), do: Helpers.rename(node, ctx, @table)
end
