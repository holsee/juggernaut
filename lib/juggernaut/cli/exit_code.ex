defmodule Juggernaut.CLI.ExitCode do
  @moduledoc """
  Exit codes shared by every `mix juggernaut*` task (see the
  [agent output guide](agent-output.md)).

  | Code | Meaning |
  | --- | --- |
  | 0 | Gate passed, or a read-only task succeeded. |
  | 1 | Gate failed or incomplete. |
  | 2 | Usage or configuration error. Nothing was scored. |
  | 3 | Infrastructure or harness error. Never a verdict. |

  When several apply the precedence is 2, then 3, then 1, then 0.
  """

  alias Juggernaut.Error

  @type t :: 0..3

  # Highest rank wins in `combine/1`.
  @rank %{0 => 0, 1 => 1, 3 => 2, 2 => 3}

  @doc "The exit code for an outcome: `:ok`, `:gate_failed` or a `Juggernaut.Error`."
  @spec of(:ok | :gate_failed | Error.t()) :: t()
  def of(:ok), do: 0
  def of(:gate_failed), do: 1
  def of(%Error{type: :infrastructure}), do: 3
  def of(%Error{type: type}) when type in [:usage, :config], do: 2

  @doc "Combines several exit codes by precedence (2, then 3, then 1, then 0)."
  @spec combine([t()]) :: t()
  def combine(codes), do: Enum.reduce(codes, 0, &higher/2)

  defp higher(code, acc) when is_map_key(@rank, code) do
    if @rank[code] > @rank[acc], do: code, else: acc
  end

  @doc """
  Ends a Mix task with `code`: returns `:ok` for 0, otherwise exits with
  `{:shutdown, code}`, which Mix turns into the process exit status.
  """
  @spec halt(t()) :: :ok | no_return()
  def halt(0), do: :ok
  def halt(code) when code in 1..3, do: exit({:shutdown, code})
end
