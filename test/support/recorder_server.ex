defmodule Juggernaut.RecorderServer do
  @moduledoc """
  A GenServer for `Juggernaut.Peer.RecorderTest` that records a probe hit on the site it
  is told, from a call, a cast or a plain message, as an app's singleton would.
  """

  use GenServer

  alias Juggernaut.Peer.Recorder

  @doc "Starts the server, not linked."
  @spec start() :: GenServer.on_start()
  def start, do: GenServer.start(__MODULE__, nil)

  @impl GenServer
  def init(state), do: {:ok, state}

  @impl GenServer
  def handle_call({:hit, site}, _from, state), do: {:reply, Recorder.hit(site), state}

  def handle_call({:task, site}, _from, state) do
    {:reply, Task.await(Task.async(fn -> Recorder.hit(site) end)), state}
  end

  @impl GenServer
  def handle_cast({:hit, site}, state) do
    Recorder.hit(site)
    {:noreply, state}
  end

  @impl GenServer
  def handle_info({:hit, site, reply_to}, state) do
    Recorder.hit(site)
    send(reply_to, {:hit, site})
    {:noreply, state}
  end
end
