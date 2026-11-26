defmodule PlainLib.Core do
  @moduledoc "The core module: held to 100%."

  @limit 10

  def clamp(x, low, high) when low <= high do
    x |> max(low) |> min(high)
  end

  def sign(0), do: :zero
  def sign(n) when n > 0, do: :positive
  def sign(_n), do: :negative

  def limit, do: @limit
end
