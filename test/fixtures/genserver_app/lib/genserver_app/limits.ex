defmodule GenserverApp.Limits do
  @moduledoc """
  A value the app computes while it starts (`GenserverApp.Application` keeps it) and its
  tests compute again: its mutants are in the boot set, and the tests that call it
  directly kill most of them on a warm worker, with no fresh boot.
  """

  @default 10

  def limit(nil), do: @default
  def limit(n) when is_integer(n) and n > 0, do: min(n, 100)

  def stored, do: :persistent_term.get({__MODULE__, :limit})
end
