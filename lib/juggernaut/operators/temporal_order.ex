defmodule Juggernaut.Operators.TemporalOrder do
  @moduledoc """
  `before?`↔`after?` on `Date`, `Time`, `DateTime` and `NaiveDateTime` (Mutare
  `temporal_order`).
  """

  use Juggernaut.Operator, name: :temporal_order

  alias Juggernaut.Operators.Helpers

  @table Helpers.pairs([{[Date, Time, DateTime, NaiveDateTime], [before?: :after?]}])

  @impl Juggernaut.Operator
  def mutate(node, ctx), do: Helpers.rename(node, ctx, @table)
end
