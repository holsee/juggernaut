defmodule Juggernaut do
  @moduledoc """
  Fast mutation testing for Elixir.

  Juggernaut is in early development; see `docs/DESIGN.md` for the design it is built to.
  """

  @version Mix.Project.config()[:version]

  @doc "The version of Juggernaut, as a string."
  @spec version() :: String.t()
  def version, do: @version
end
