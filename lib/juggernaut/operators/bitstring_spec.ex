defmodule Juggernaut.Operators.BitstringSpec do
  @moduledoc """
  The encoding of a bitstring segment (Mutare `bitstring_spec`): `utf8`, `utf16` and
  `utf32` → each other encoding (endianness dropped for `utf8`), and for `utf16`/`utf32`
  `big`↔`little` (a bare one gets `little`). Runtime constructors only.

  Mutare also drops a candidate whose bytes equal the original's for a literal value;
  Juggernaut does not, so such a mutant is equivalent and may be triaged.
  """

  use Juggernaut.Operator, name: :bitstring_spec

  @encodings [:utf8, :utf16, :utf32]

  @impl Juggernaut.Operator
  def mutate({:"::", meta, [value, type]}, _ctx) do
    words = words(type)

    case Enum.filter(words, &(&1 in [:__other__ | @encodings])) do
      [encoding] when encoding != :__other__ ->
        others = words -- [encoding]
        variants = encodings(encoding, others) ++ endianness(encoding, others)
        for words <- variants, do: {nil, {:"::", meta, [value, build(words)]}}

      _other ->
        []
    end
  end

  def mutate(_node, _ctx), do: []

  defp encodings(encoding, others) do
    for new <- @encodings, new != encoding do
      if new == :utf8, do: [new | others -- [:big, :little]], else: [new | others]
    end
  end

  defp endianness(:utf8, _others), do: []

  defp endianness(encoding, others) do
    cond do
      :big in others -> [[encoding | replace(others, :big, :little)]]
      :little in others -> [[encoding | replace(others, :little, :big)]]
      true -> [[encoding, :little | others]]
    end
  end

  defp replace(words, old, new), do: Enum.map(words, &if(&1 == old, do: new, else: &1))

  defp words({:-, _meta, [left, right]}), do: words(left) ++ words(right)
  defp words({name, _meta, context}) when is_atom(name) and is_atom(context), do: [name]
  defp words(_other), do: [:__other__]

  defp build([word]), do: {word, [], nil}
  defp build([word | rest]), do: {:-, [], [{word, [], nil}, build(rest)]}
end
