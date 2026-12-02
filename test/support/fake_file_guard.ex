defmodule Juggernaut.FakeFileGuard do
  @moduledoc """
  A `Juggernaut.FileGuard` whose answers a test scripts, per operation, in the calling
  process (`script/1`): an operation with no answer is done by the real guard. Each call is
  recorded (`calls/0`) with its target and the guard options it was given, so a test can
  see which caller a module names. For the `:file_guard` of `Juggernaut.Store.Lock` and
  `Juggernaut.Sandbox.Sync`.
  """

  alias Juggernaut.FileGuard

  @doc """
  The answers, by operation (`:write`, `:rm`, `:ln`, `:rename`): a value, or a function of
  the call's arguments (a list) giving one.
  """
  def script(answers) do
    Process.put({__MODULE__, :answers}, answers)
    Process.put({__MODULE__, :calls}, [])
    :ok
  end

  @doc "The calls made since `script/1`, in order: `{operation, args}`."
  def calls, do: Process.get({__MODULE__, :calls}, []) |> Enum.reverse()

  def write(target, contents, opts), do: answer(:write, [target, contents, opts])
  def rm(target, opts), do: answer(:rm, [target, opts])
  def ln(from, to, opts), do: answer(:ln, [from, to, opts])
  def rename(from, to, opts), do: answer(:rename, [from, to, opts])

  defp answer(op, args) do
    Process.put({__MODULE__, :calls}, [{op, args} | Process.get({__MODULE__, :calls}, [])])

    case Map.fetch(Process.get({__MODULE__, :answers}, %{}), op) do
      {:ok, fun} when is_function(fun, 1) -> fun.(args)
      {:ok, value} -> value
      :error -> apply(FileGuard, op, args)
    end
  end
end
