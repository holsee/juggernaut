defmodule Juggernaut.Operators.Datetime do
  @moduledoc """
  A date or time sigil moved by one unit (Mutare `datetime`): `~D`, `~N` and `~U` by one
  day, `~T` by one second. A value that cannot move forward (the year 9999) moves back.
  A sigil whose contents do not parse is left alone.
  """

  use Juggernaut.Operator, name: :datetime

  alias Juggernaut.Operators.Helpers

  @impl Juggernaut.Operator
  def mutate({sigil, _meta, _args} = node, _ctx)
      when sigil in [:sigil_D, :sigil_N, :sigil_U, :sigil_T] do
    with {:ok, _name, text, modifiers} <- Helpers.sigil_content(node),
         {:ok, value} <- parse(sigil, String.trim(text)) do
      [{nil, Helpers.sigil(sigil, shift(value), modifiers)}]
    else
      _other -> []
    end
  end

  def mutate(_node, _ctx), do: []

  defp parse(:sigil_D, text), do: Date.from_iso8601(text)
  defp parse(:sigil_N, text), do: NaiveDateTime.from_iso8601(text)
  defp parse(:sigil_T, text), do: Time.from_iso8601(text)

  defp parse(:sigil_U, text) do
    with {:ok, value, _offset} <- DateTime.from_iso8601(text), do: {:ok, value}
  end

  defp shift(%Time{} = time), do: time |> Time.add(1, :second) |> Time.to_iso8601()

  defp shift(%module{year: year} = value) do
    forward = module.shift(value, day: 1)

    shifted =
      if year == 9999 and forward.year != 9999, do: module.shift(value, day: -1), else: forward

    module.to_iso8601(shifted)
  end
end
