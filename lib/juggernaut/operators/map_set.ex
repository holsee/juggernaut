defmodule Juggernaut.Operators.MapSet do
  @moduledoc "`MapSet.union`↔`MapSet.intersection` (Mutare `map_set`)."

  use Juggernaut.Operator, name: :map_set

  alias Juggernaut.Operators.Helpers

  @table Helpers.pairs([{[MapSet], [union: :intersection]}])

  @impl Juggernaut.Operator
  def mutate(node, ctx), do: Helpers.rename(node, ctx, @table)
end
