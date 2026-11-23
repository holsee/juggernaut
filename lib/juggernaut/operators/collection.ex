defmodule Juggernaut.Operators.Collection do
  @moduledoc """
  Renames a collection call to its complement, arity kept (Mutare `collection`):
  `filter`↔`reject`, `all?`↔`any?`, `min`↔`max`, `min_by`↔`max_by`, `take`↔`drop` (and
  their `_while` and `_every` forms), `sum`↔`product` on `Enum`; `filter`↔`reject` and
  `take`↔`drop` on `Map`, `Keyword` and `Stream`; `first`↔`last` and `foldl`↔`foldr` on
  `List`; `filter`↔`reject` on `MapSet`.
  """

  use Juggernaut.Operator, name: :collection

  alias Juggernaut.Operators.Helpers

  @table Helpers.pairs([
           {[Enum],
            [
              filter: :reject,
              all?: :any?,
              min: :max,
              min_by: :max_by,
              take: :drop,
              take_while: :drop_while,
              take_every: :drop_every,
              sum: :product
            ]},
           {[Map, Keyword, Stream], [filter: :reject, take: :drop]},
           {[Stream], [take_while: :drop_while, take_every: :drop_every]},
           {[List], [first: :last, foldl: :foldr]},
           {[MapSet], [filter: :reject]}
         ])

  @impl Juggernaut.Operator
  def mutate(node, ctx), do: Helpers.rename(node, ctx, @table)
end
