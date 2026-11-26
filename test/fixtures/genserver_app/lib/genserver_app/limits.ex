defmodule GenserverApp.Limits do
  @moduledoc """
  Values the app computes while it starts (`GenserverApp.Application` keeps them) and its
  tests compute again: their mutants are in the boot set.

  `limit/1`'s tests check it against constants, so most of its mutants fail them in a
  real boot too. `window/1`'s only test compares what boot kept with a fresh call: with a
  mutant on from boot both sides agree and the test passes, so its mutants survive,
  although the test fails on a warm worker, where boot ran the original code.
  """

  @default 10

  def limit(nil), do: @default
  def limit(n) when is_integer(n) and n > 0, do: min(n, 100)

  def stored, do: :persistent_term.get({__MODULE__, :limit})

  def window(seconds), do: min(seconds, 60)

  def stored_window, do: :persistent_term.get({__MODULE__, :window})
end
