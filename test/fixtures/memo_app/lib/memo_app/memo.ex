defmodule MemoApp.Memo do
  @moduledoc """
  `MemoApp.Math.compute/1` memoised in a public ETS table the app owns: a worker that
  kept the table between jobs would never run a mutant of `compute/1` again.
  """

  def value(x) do
    case :ets.lookup(:memo_app_memo, x) do
      [{^x, value}] ->
        value

      [] ->
        value = MemoApp.Math.compute(x)
        :ets.insert(:memo_app_memo, {x, value})
        value
    end
  end
end
