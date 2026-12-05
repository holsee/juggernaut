defmodule Data.Limit do
  @moduledoc "A limit read at run time from a data file under lib/ (F4)."

  def limit, do: Path.join(__DIR__, "limit.txt") |> File.read!() |> String.trim() |> String.to_integer()

  def over?(n), do: n > limit()
end
