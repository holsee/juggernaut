defmodule Juggernaut.Operators.PatternWildcard do
  @moduledoc """
  A variable bound more than once in one pattern → `_` at one occurrence, removing the
  equality constraint (Mutare `pattern_wildcard`). One mutant per occurrence.

  Mutare replaces both occurrences in one mutant when the variable appears exactly
  twice and is unused elsewhere; Juggernaut always makes one mutant per occurrence.
  """

  use Juggernaut.Operator, name: :pattern_wildcard, positions: [:pattern]

  alias Juggernaut.Mutator.AST

  @impl Juggernaut.Operator
  def mutate({name, _meta, _context} = node, ctx) do
    if AST.named_var?(node) and MapSet.member?(ctx.repeated, name),
      do: [{nil, {:_, [], nil}}],
      else: []
  end

  def mutate(_node, _ctx), do: []
end
