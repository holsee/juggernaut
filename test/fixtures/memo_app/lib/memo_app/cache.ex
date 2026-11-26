defmodule MemoApp.Cache do
  @moduledoc """
  `MemoApp.Math.scale/1` memoised in a server's state: a worker that kept the server's
  state between jobs would never run a mutant of `scale/1` again, and a mutant's wrong
  value stays there for the control that follows it.
  """
  use GenServer

  def start_link(_opts), do: GenServer.start_link(__MODULE__, %{}, name: __MODULE__)

  def get(x), do: GenServer.call(__MODULE__, {:get, x})

  @impl GenServer
  def init(memo), do: {:ok, memo}

  @impl GenServer
  def handle_call({:get, x}, _from, memo) do
    case memo do
      %{^x => value} ->
        {:reply, value, memo}

      %{} ->
        value = MemoApp.Math.scale(x)
        {:reply, value, Map.put(memo, x, value)}
    end
  end
end
