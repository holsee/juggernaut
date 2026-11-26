defmodule Juggernaut.Parallel do
  @moduledoc """
  Maps over a collection a scheduler each at once, for work on files (reading, parsing,
  writing) whose results do not depend on their order.
  """

  @doc """
  `fun` applied to each of `items`, in parallel, with no time limit; the results in no
  particular order.
  """
  @spec map(Enumerable.t(), (term() -> result)) :: [result] when result: term()
  def map(items, fun) do
    items
    |> Task.async_stream(fun, ordered: false, timeout: :infinity)
    |> Enum.map(fn {:ok, result} -> result end)
  end
end
