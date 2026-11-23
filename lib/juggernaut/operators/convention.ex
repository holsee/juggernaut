defmodule Juggernaut.Operators.Convention do
  @moduledoc """
  Swaps convention atoms for their counterpart (Mutare `convention`): a tuple tagged
  `:ok`↔`:error` or `:cont`↔`:halt`, and a bare `:lt`↔`:gt`. Also in patterns.
  """

  use Juggernaut.Operator, name: :convention, positions: [:runtime, :guard, :pattern]

  alias Juggernaut.Mutator.AST

  @tags %{ok: :error, error: :ok, cont: :halt, halt: :cont}
  @bare %{lt: :gt, gt: :lt}

  @impl Juggernaut.Operator
  def mutate(node, _ctx) do
    case AST.tuple_elements(node) do
      {:ok, [tag | rest]} -> tagged(node, tag, rest)
      _other -> bare(node)
    end
  end

  defp tagged({_form, meta, _args}, tag, rest) do
    case AST.literal_value(tag) do
      {:ok, atom} when is_map_key(@tags, atom) ->
        [{nil, AST.tuple([AST.literal(Map.fetch!(@tags, atom)) | rest], meta)}]

      _other ->
        []
    end
  end

  defp bare(node) do
    case AST.literal_value(node) do
      {:ok, atom} when is_map_key(@bare, atom) -> [{nil, AST.literal(Map.fetch!(@bare, atom))}]
      _other -> []
    end
  end
end
