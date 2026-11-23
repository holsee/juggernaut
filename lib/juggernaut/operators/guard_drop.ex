defmodule Juggernaut.Operators.GuardDrop do
  @moduledoc """
  Removes the `when` guard of a function head or a single-pattern clause (Mutare
  `guard_drop`): `def`, `defp`, `case`, `receive`, `fn` and generators.

  As in Mutare, it applies only when no other enabled family mutates inside the guard;
  `Juggernaut.Mutator` drops it otherwise, since it knows every mutant of the clause.
  """

  use Juggernaut.Operator, name: :guard_drop, positions: [:guard]

  @impl Juggernaut.Operator
  def mutate({:when, _meta, [head, _guard]}, _ctx), do: [{nil, head}]
  def mutate(_node, _ctx), do: []
end
