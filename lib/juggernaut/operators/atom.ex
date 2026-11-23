defmodule Juggernaut.Operators.Atom do
  @moduledoc """
  A literal atom → `:juggernaut` (Mutare `atom`).

  Not `true`, `false` or `nil` (`boolean` and `return_value` own them), not the
  convention atoms `convention` swaps (`:ok`, `:error`, `:cont`, `:halt`, `:lt`, `:gt`),
  not `:infinity` in a timeout position. In patterns, only in clause patterns (`case`,
  `receive`, `fn`, `with`, `for`), never in function heads or matches. A keyword key
  (`open?:` in a map or an option list) becomes `juggernaut:`; block keys (`do:`) and
  struct fields are never offered.
  """

  use Juggernaut.Operator, name: :atom, positions: [:runtime, :guard, :pattern]

  alias Juggernaut.Mutator.AST

  @key {:__block__, [format: :keyword], [:juggernaut]}
  @excluded [true, false, nil, :ok, :error, :cont, :halt, :lt, :gt, :juggernaut]

  @impl Juggernaut.Operator
  def mutate(_node, %{position: :pattern, pattern: pattern}) when pattern != :clause, do: []
  def mutate(node, %{key?: true}), do: key(node)

  def mutate(node, ctx) do
    case AST.literal_value(node) do
      {:ok, atom} when is_atom(atom) and atom not in @excluded ->
        if atom == :infinity and ctx.timeout?, do: [], else: [{nil, AST.literal(:juggernaut)}]

      _other ->
        []
    end
  end

  defp key(node) do
    case AST.literal_value(node) do
      {:ok, atom} when is_atom(atom) and atom != :juggernaut -> [{nil, @key}]
      _other -> []
    end
  end
end
