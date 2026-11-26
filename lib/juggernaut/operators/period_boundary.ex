defmodule Juggernaut.Operators.PeriodBoundary do
  @moduledoc """
  Swaps the start and end of a period (Mutare `period_boundary`):
  `Date.beginning_of_month`↔`end_of_month`, `Date.beginning_of_week`↔`end_of_week`,
  `NaiveDateTime.beginning_of_day`↔`end_of_day`.
  """

  use Juggernaut.Operator, name: :period_boundary

  alias Juggernaut.Operators.Helpers

  @table Helpers.pairs([
           {[Date], [beginning_of_month: :end_of_month, beginning_of_week: :end_of_week]},
           {[NaiveDateTime], [beginning_of_day: :end_of_day]}
         ])

  @impl Juggernaut.Operator
  def mutate(node, ctx), do: Helpers.rename(node, ctx, @table)
end
