defmodule Juggernaut.Operators.Tuple do
  @moduledoc """
  A non-empty tuple literal → `{}` (Mutare `tuple`). Not in patterns, and not in the
  pattern of a `match?/2` when the tuple binds a variable: `match?({:ok, info} when
  ok?(info), x)` with `{}` leaves `info` unbound in the guard, so the mutant would not
  compile.
  """

  use Juggernaut.Operator, name: :tuple, positions: [:runtime, :guard]

  alias Juggernaut.Mutator.AST

  @impl Juggernaut.Operator
  def mutate(node, ctx) do
    case AST.tuple_elements(node) do
      {:ok, [_ | _] = elements} ->
        if Map.get(ctx, :match_pattern?, false) and binds?(elements),
          do: [],
          else: [{nil, {:{}, [], []}}]

      _other ->
        []
    end
  end

  # Whether the pattern binds a variable: one not `_`-prefixed and not pinned.
  defp binds?(ast) do
    {_ast, found?} =
      Macro.prewalk(ast, false, fn
        {:^, _meta, _args}, found? ->
          {nil, found?}

        {name, _meta, context} = node, found? when is_atom(name) and is_atom(context) ->
          {node, found? or not String.starts_with?(Atom.to_string(name), "_")}

        node, found? ->
          {node, found?}
      end)

    found?
  end
end
