defmodule Juggernaut.Operators.StringSigil do
  @moduledoc """
  A `~s` or `~S` sigil → `""` (`empty`) and `"juggernaut"` (`sentinel`) (Mutare
  `string_sigil`).
  """

  use Juggernaut.Operator,
    name: :string_sigil,
    positions: [:runtime, :guard],
    variants: ~w(empty sentinel)

  alias Juggernaut.Operators.Helpers

  @impl Juggernaut.Operator
  def mutate({sigil, _meta, [_content, _modifiers]} = node, _ctx)
      when sigil in [:sigil_s, :sigil_S] do
    text =
      case Helpers.sigil_content(node) do
        {:ok, _name, text, _modifiers} -> text
        :error -> nil
      end

    for {variant, new} <- [{"empty", ""}, {"sentinel", Helpers.sentinel()}],
        new != text,
        do: {variant, Helpers.string(new)}
  end

  def mutate(_node, _ctx), do: []
end
