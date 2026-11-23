defmodule Juggernaut.Error do
  @moduledoc """
  An error that stops a task before or instead of a verdict.

  The `type` decides the exit code (`Juggernaut.CLI.ExitCode`):

    * `:usage` - a bad flag, an unknown id, a task not yet available: exit 2;
    * `:config` - an invalid `.juggernaut.exs` or environment: exit 2;
    * `:infrastructure` - the harness failed (lock held, worker boot, ...): exit 3.

  An infrastructure error is never a verdict about the code under test.
  """

  @enforce_keys [:type, :message]
  defexception [:type, :message, details: %{}]

  @type type :: :usage | :config | :infrastructure
  @type t :: %__MODULE__{type: type(), message: String.t(), details: map()}

  @doc "A usage error: bad arguments, unknown ids. Exit 2."
  @spec usage(String.t(), map()) :: t()
  def usage(message, details \\ %{}), do: build(:usage, message, details)

  @doc "A configuration error: invalid `.juggernaut.exs` or refused environment. Exit 2."
  @spec config(String.t(), map()) :: t()
  def config(message, details \\ %{}), do: build(:config, message, details)

  @doc "An infrastructure or harness error. Exit 3, never scored as a verdict."
  @spec infrastructure(String.t(), map()) :: t()
  def infrastructure(message, details \\ %{}), do: build(:infrastructure, message, details)

  @doc """
  The usage error a task returns while the slice that implements it has not landed.
  """
  @spec unavailable(String.t(), String.t()) :: t()
  def unavailable(task, slice) do
    usage("#{task} is not yet available (slice #{slice})", %{task: task, slice: slice})
  end

  @doc """
  The `error` object of the agent and JSON error document (`DESIGN.md` §5.2): `type`,
  `message` and each detail, all under string keys.
  """
  @spec to_map(t()) :: %{String.t() => term()}
  def to_map(%__MODULE__{} = error) do
    error.details
    |> Map.new(fn {key, value} -> {to_string(key), value} end)
    |> Map.merge(%{"type" => Atom.to_string(error.type), "message" => error.message})
  end

  defp build(type, message, details) when is_binary(message) and is_map(details) do
    %__MODULE__{type: type, message: message, details: details}
  end
end
