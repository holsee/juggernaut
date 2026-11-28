defmodule Juggernaut.TestRef do
  @moduledoc """
  One ExUnit test, as recorded for a mutant (design notes §14.1).

  `id` is `file:line` (the form `mix test` accepts). `duration_ms` and `outcome` are
  those of the run that recorded the reference, `nil` when the test did not run.
  """

  @enforce_keys [:id, :module, :name, :file, :line]
  defstruct [:id, :module, :name, :file, :line, :duration_ms, :outcome]

  @type outcome :: :passed | :failed | :excluded | :skipped

  @type t :: %__MODULE__{
          id: String.t(),
          module: module(),
          name: atom(),
          file: String.t(),
          line: pos_integer(),
          duration_ms: non_neg_integer() | nil,
          outcome: outcome() | nil
        }

  @doc "The outcomes a test can have."
  @spec outcomes() :: [outcome()]
  def outcomes, do: [:passed, :failed, :excluded, :skipped]
end
