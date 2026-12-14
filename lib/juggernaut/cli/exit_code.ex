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
  | 131, 143 | Stopped by SIGQUIT or SIGTERM (128 + the signal). Never a verdict. |

  When several of 0 to 3 apply the precedence is 2, then 3, then 1, then 0. A task never
  returns 131 or 143: `Juggernaut.CLI.Stop` halts the VM with them.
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
  # One clause: with a clause per outcome Dialyzer types halt/1 by the returning one alone,
  # (0), and reports every call with a literal 1 to 3 as a call that will not succeed.
  def halt(code) when code in 0..3,
    do: if(code == 0, do: :ok, else: exit({:shutdown, code}))
end
