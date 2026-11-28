defmodule Juggernaut.View.JSON do
  @moduledoc """
  JSON encoding for the machine formats (design notes §5.2).

  Documents are built from `Jason.OrderedObject`s so keys keep the documented order.
  Strings that reach a document (diffs, source excerpts, test names, reasons) may hold
  bytes that are not UTF-8; `Jason` refuses those (deps:jason), so every binary is
  scrubbed first, each invalid sequence replaced with U+FFFD.
  """

  @doc "An ordered JSON object from `{key, value}` pairs."
  @spec object([{String.t(), term()}]) :: Jason.OrderedObject.t()
  def object(pairs), do: Jason.OrderedObject.new(pairs)

  @doc "Encodes `term` compactly after `scrub/1`. Never pretty: NDJSON lines are one line."
  @spec encode!(term()) :: String.t()
  def encode!(term), do: term |> scrub() |> Jason.encode!()

  @doc "Replaces invalid UTF-8 in every binary of `term` (keys too) with U+FFFD."
  @spec scrub(term()) :: term()
  def scrub(binary) when is_binary(binary), do: String.replace_invalid(binary)

  def scrub(%Jason.OrderedObject{values: values}),
    do: %Jason.OrderedObject{values: Enum.map(values, fn {k, v} -> {scrub(k), scrub(v)} end)}

  def scrub(list) when is_list(list), do: Enum.map(list, &scrub/1)

  def scrub(map) when is_map(map) and not is_struct(map),
    do: Map.new(map, fn {k, v} -> {scrub(k), scrub(v)} end)

  def scrub(other), do: other
end
