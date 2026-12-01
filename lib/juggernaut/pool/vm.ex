defmodule Juggernaut.Pool.Vm do
  @moduledoc """
  How a `Juggernaut.Pool.Worker` starts, calls and stops the VM it runs jobs in. This
  module is the real one, an OTP `:peer`; the worker's `:vm` option names another module
  with the same callbacks (and the argument its `start/2` takes), which is how the
  worker's and the pool's own tests run a worker's whole life (boots, jobs, deadlines,
  deaths, spares, recycles) in the test VM with a process standing in for the peer
  (HOL-150). The fixture tests run the real one end to end.

  A VM is a process linked to the caller of `start/2` (the worker's holder): one that
  dies takes the holder with it.
  """

  @doc """
  Starts a VM linked to the caller with `peer_opts` (`:peer.start_link/1`'s map); `arg`
  is the option's argument (none for the real one). `{:error, {:start, reason}}` when it
  does not start.
  """
  @callback start(arg :: term(), peer_opts :: map()) :: {:ok, pid()} | {:error, term()}

  @doc """
  Calls `module.fun(args)` in the VM within `timeout`, as `:peer.call/5`: an exception
  raised there is raised again, and a deadline or a VM that is gone exits.
  """
  @callback call(pid(), module(), atom(), list(), timeout()) :: term()

  @doc "Stops the VM, waiting for it to go; a VM already gone is `:ok`."
  @callback stop(pid()) :: :ok

  @behaviour __MODULE__

  @impl true
  def start(_arg, peer_opts) do
    case :peer.start_link(peer_opts) do
      # A peer without distribution still names its node (`:nonode@nohost`).
      {:ok, peer, _node} -> {:ok, peer}
      {:error, reason} -> {:error, {:start, reason}}
    end
  end

  @impl true
  defdelegate call(peer, module, fun, args, timeout), to: :peer

  @impl true
  def stop(peer) do
    :peer.stop(peer)
  catch
    :exit, _gone -> :ok
  end
end
