defmodule Juggernaut.Operators.ReturnValue do
  @moduledoc """
  Replaces each return path of a `def`, `defp` or `fn` clause with a constant of its
  shape (Mutare `return_value`):

  | tail | `empty` | `sentinel` |
  | --- | --- | --- |
  | numeric (`a + b`, `div(a, b)`, `-n`) | `0` | `1` |
  | string concatenation (`a <> b`) | `""` | `"juggernaut"` |
  | list expression (`a ++ b`, `a -- b`) | `[]` | `[:juggernaut]` |
  | anything else | `nil` | `:juggernaut` |

  Not a return path: literals (their families own them; bare atoms are eligible),
  `nil`, boolean expressions (`conditional`), control forms (each branch is one), raising
  calls, and every tail of a unit-returning function (all paths `:ok` or `nil`, no
  `@impl`). A replacement equal to the original is omitted, and one another family
  already makes at the same node is dropped by the mutator.
  """

  use Juggernaut.Operator, name: :return_value, variants: ~w(empty sentinel)

  alias Juggernaut.Mutator.AST
  alias Juggernaut.Mutator.Tails
  alias Juggernaut.Operators.Conditional
  alias Juggernaut.Operators.Helpers

  @numeric [:+, :-, :*, :/, :div, :rem, :abs]
  @raising [:raise, :reraise, :throw, :exit]

  @impl Juggernaut.Operator
  def mutate(node, %{tail?: true, unit?: false, position: :runtime} = ctx) do
    if eligible?(node, ctx) do
      node
      |> shape()
      |> Enum.reject(fn {_variant, new} -> AST.same?(new, node) end)
    else
      []
    end
  end

  def mutate(_node, _ctx), do: []

  defp eligible?(node, ctx) do
    not (excluded_literal?(node) or Conditional.boolean?(node, ctx) or Tails.control?(node) or
           raising?(node))
  end

  defp excluded_literal?({:__block__, _meta, [value]}) when is_atom(value),
    do: value in [nil, true, false]

  defp excluded_literal?({:__block__, _meta, [value]}) when not is_tuple(value), do: true
  defp excluded_literal?({:<<>>, meta, _parts}), do: Keyword.has_key?(meta, :delimiter)

  defp excluded_literal?({name, _meta, _args}) when is_atom(name),
    do: String.starts_with?(Atom.to_string(name), "sigil_")

  defp excluded_literal?(_node), do: false

  defp raising?({fun, _meta, args}) when fun in @raising and is_list(args), do: true
  defp raising?(_node), do: false

  defp shape({op, _meta, args}) when op in @numeric and is_list(args),
    do: [{"empty", AST.literal(0)}, {"sentinel", AST.literal(1)}]

  defp shape({:<>, _meta, [_left, _right]}),
    do: [{"empty", Helpers.string("")}, {"sentinel", Helpers.string(Helpers.sentinel())}]

  defp shape({op, _meta, [_left, _right]}) when op in [:++, :--],
    do: [{"empty", AST.literal([])}, {"sentinel", AST.literal([AST.literal(:juggernaut)])}]

  defp shape(_node), do: [{"empty", AST.literal(nil)}, {"sentinel", AST.literal(:juggernaut)}]
end
