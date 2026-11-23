defmodule Juggernaut.Operators.MapKeyword do
  @moduledoc """
  Swaps the insertion functions of `Map` and `Keyword` at arity 3 (Mutare `map_keyword`):
  `put`↔`put_new`, `put`↔`replace`, `put_new`↔`replace`, `replace`↔`replace!`.
  """

  use Juggernaut.Operator, name: :map_keyword

  alias Juggernaut.Operators.Helpers

  @swaps [
    put: [:put_new, :replace],
    put_new: [:put, :replace],
    replace: [:put, :put_new, :replace!],
    replace!: [:replace]
  ]
  @table for module <- [Map, Keyword],
             {fun, targets} <- @swaps,
             into: %{},
             do: {{module, fun, 3}, targets}

  @impl Juggernaut.Operator
  def mutate(node, ctx), do: Helpers.rename(node, ctx, @table)
end
