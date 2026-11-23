defmodule Juggernaut.Operators.Charlist do
  @moduledoc """
  A `~c` or `~C` charlist → `~c""` (`empty`) and `~c"juggernaut"` (`sentinel`); a plain
  `'...'` charlist gets only the sentinel (`list` makes the empty one) (Mutare
  `charlist`).
  """

  use Juggernaut.Operator,
    name: :charlist,
    positions: [:runtime, :guard],
    variants: ~w(empty sentinel)

  alias Juggernaut.Operators.Helpers

  @impl Juggernaut.Operator
  def mutate({sigil, _meta, [_content, _modifiers]} = node, _ctx)
      when sigil in [:sigil_c, :sigil_C] do
    text =
      case Helpers.sigil_content(node) do
        {:ok, _name, text, _modifiers} -> text
        :error -> nil
      end

    replacements([{"empty", ""}, {"sentinel", Helpers.sentinel()}], text)
  end

  def mutate({:__block__, meta, [chars]}, _ctx) when is_list(chars) do
    if Keyword.get(meta, :delimiter) == "'",
      do: replacements([{"sentinel", Helpers.sentinel()}], List.to_string(chars)),
      else: []
  end

  def mutate(_node, _ctx), do: []

  defp replacements(candidates, text) do
    for {variant, new} <- candidates, new != text, do: {variant, Helpers.sigil(:sigil_c, new, [])}
  end
end
