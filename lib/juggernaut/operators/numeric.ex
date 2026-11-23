defmodule Juggernaut.Operators.Numeric do
  @moduledoc """
  Numeric function pairs (Mutare `numeric`): `min`↔`max`, `round`↔`trunc`,
  `ceil`↔`floor` (Kernel, also in guards), `Float.ceil`↔`Float.floor`,
  `Float.max_finite`↔`Float.min_finite`.
  """

  use Juggernaut.Operator, name: :numeric, positions: [:runtime, :guard]

  alias Juggernaut.Operators.Helpers

  @kernel Helpers.pairs([{[Kernel], [min: :max, round: :trunc, ceil: :floor]}])
  @float Helpers.pairs([{[Float], [ceil: :floor, max_finite: :min_finite]}])

  @impl Juggernaut.Operator
  def mutate(node, %{position: :guard} = ctx), do: Helpers.rename(node, ctx, @kernel)
  def mutate(node, ctx), do: Helpers.rename(node, ctx, Map.merge(@kernel, @float))
end
