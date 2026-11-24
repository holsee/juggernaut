defmodule Juggernaut.FootprintTarget do
  @moduledoc "Functions for `Juggernaut.Peer.FootprintTest` to call and not call."

  @doc "Calls the private `double/1`."
  @spec total(integer()) :: integer()
  def total(x), do: double(x) + 1

  @doc "Never called by the footprint tests."
  @spec unused() :: :ok
  def unused, do: :ok

  defp double(x), do: x * 2
end
