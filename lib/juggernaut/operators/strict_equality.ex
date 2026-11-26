defmodule Juggernaut.Operators.StrictEquality do
  @moduledoc """
  `===`→`==` and `!==`→`!=`, one way (Mutare `strict_equality`): tests whether the
  integer/float distinction matters.
  """

  use Juggernaut.Operator,
    name: :strict_equality,
    positions: [:runtime, :guard],
    variants: ~w(== !=)

  alias Juggernaut.Operators.Helpers

  @impl Juggernaut.Operator
  def mutate(node, ctx), do: Helpers.swap(node, ctx, %{===: [:==], !==: [:!=]})
end
