defmodule Juggernaut.Operators.WordList do
  @moduledoc """
  A non-interpolated `~w` or `~W` word list → `~w()` (`empty`) and `~w(juggernaut)`
  (`sentinel`), modifiers kept (Mutare `word_list`). The empty one is not made on the
  right of `in` in a guard.
  """

  use Juggernaut.Operator,
    name: :word_list,
    positions: [:runtime, :guard],
    variants: ~w(empty sentinel)

  alias Juggernaut.Operators.Helpers

  @impl Juggernaut.Operator
  def mutate({sigil, _meta, _args} = node, ctx) when sigil in [:sigil_w, :sigil_W] do
    case Helpers.sigil_content(node) do
      {:ok, _name, text, modifiers} ->
        for {variant, new} <- candidates(ctx),
            String.split(new) != String.split(text),
            do: {variant, Helpers.sigil(:sigil_w, new, modifiers)}

      :error ->
        []
    end
  end

  def mutate(_node, _ctx), do: []

  defp candidates(%{in_rhs?: true}), do: [{"sentinel", Helpers.sentinel()}]
  defp candidates(_ctx), do: [{"empty", ""}, {"sentinel", Helpers.sentinel()}]
end
