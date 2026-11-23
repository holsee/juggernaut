defmodule Juggernaut.Operators.KeywordDelete do
  @moduledoc "`Keyword.delete/2`↔`Keyword.delete_first/2` (Mutare `keyword_delete`)."

  use Juggernaut.Operator, name: :keyword_delete

  alias Juggernaut.Operators.Helpers

  @table %{{Keyword, :delete, 2} => [:delete_first], {Keyword, :delete_first, 2} => [:delete]}

  @impl Juggernaut.Operator
  def mutate(node, ctx), do: Helpers.rename(node, ctx, @table)
end
