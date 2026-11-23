defmodule Juggernaut.Operators.String do
  @moduledoc """
  A string literal, plain or interpolated → `""` (`empty`) and `"juggernaut"`
  (`sentinel`) (Mutare `string`). In a pattern only the sentinel is made, and only for a
  plain string. A replacement equal to the original is omitted.
  """

  use Juggernaut.Operator,
    name: :string,
    positions: [:runtime, :guard, :pattern],
    variants: ~w(empty sentinel)

  alias Juggernaut.Operators.Helpers

  @impl Juggernaut.Operator
  def mutate(node, ctx) do
    case string(node) do
      {:ok, text} -> replacements(text, ctx.position)
      :error -> []
    end
  end

  defp string({:<<>>, meta, parts}) when is_list(parts) do
    if string_delimiter?(meta), do: {:ok, :interpolated}, else: :error
  end

  defp string({:__block__, meta, [text]}) when is_binary(text) do
    if string_delimiter?(meta), do: {:ok, text}, else: :error
  end

  defp string(_node), do: :error

  defp string_delimiter?(meta), do: Keyword.get(meta, :delimiter) in ["\"", ~s(""")]

  defp replacements(:interpolated, :pattern), do: []

  defp replacements(text, position) do
    candidates =
      if position == :pattern,
        do: [{"sentinel", Helpers.sentinel()}],
        else: [{"empty", ""}, {"sentinel", Helpers.sentinel()}]

    for {variant, new} <- candidates, new != text, do: {variant, Helpers.string(new)}
  end
end
