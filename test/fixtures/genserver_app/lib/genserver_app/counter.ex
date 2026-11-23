defmodule GenserverApp.Counter do
  @moduledoc """
  A singleton the app starts. Its callbacks are reached by a call (attributed to the
  calling test), a delayed cast and a timer (attributed to no test).
  """
  use GenServer

  def start_link(_opts), do: GenServer.start_link(__MODULE__, 0, name: __MODULE__)

  def bump(n), do: GenServer.call(__MODULE__, {:bump, n})
  def total, do: GenServer.call(__MODULE__, :total)
  def ticks, do: GenServer.call(__MODULE__, :ticks)
  def tick_in(ms), do: GenServer.call(__MODULE__, {:tick_in, ms})

  # A cast that arrives later, from a timer of the caller's.
  def bump_later(n, ms), do: Process.send_after(__MODULE__, {:"$gen_cast", {:add, n}}, ms)

  @impl GenServer
  def init(total), do: {:ok, %{total: total, ticks: 0}}

  @impl GenServer
  def handle_call({:bump, n}, _from, state) do
    total = state.total + n
    {:reply, total, %{state | total: total}}
  end

  def handle_call(:total, _from, state), do: {:reply, state.total, state}
  def handle_call(:ticks, _from, state), do: {:reply, state.ticks, state}

  def handle_call({:tick_in, ms}, _from, state) do
    Process.send_after(self(), :tick, ms)
    {:reply, :ok, state}
  end

  @impl GenServer
  def handle_cast({:add, n}, state), do: {:noreply, %{state | total: state.total - -n}}

  @impl GenServer
  def handle_info(:tick, state), do: {:noreply, %{state | ticks: state.ticks + 1}}
end
