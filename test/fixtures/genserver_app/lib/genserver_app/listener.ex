defmodule GenserverApp.Listener do
  @moduledoc """
  A subscriber the app starts on the `GenserverApp.Bus` registry. A broadcast reaches it
  as a plain message sent from the broadcaster's process (`Registry.dispatch/3`), so its
  handler runs for no test.
  """
  use GenServer

  @topic :scores

  def start_link(_opts), do: GenServer.start_link(__MODULE__, 0, name: __MODULE__)

  def broadcast(n) do
    Registry.dispatch(GenserverApp.Bus, @topic, fn entries ->
      Enum.each(entries, fn {pid, _value} -> send(pid, {:score, n}) end)
    end)
  end

  def total, do: GenServer.call(__MODULE__, :total)

  @impl GenServer
  def init(total) do
    Registry.register(GenserverApp.Bus, @topic, nil)
    {:ok, total}
  end

  @impl GenServer
  def handle_call(:total, _from, total), do: {:reply, total, total}

  @impl GenServer
  def handle_info({:score, n}, total), do: {:noreply, total + n}
end
