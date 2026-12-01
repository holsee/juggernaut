defmodule Juggernaut.FakeVm do
  @moduledoc """
  A `Juggernaut.Pool.Vm` that is a process in the test VM, so a worker's and a pool's
  tests run a worker's whole life with no VM booted (HOL-150). A worker takes it as
  `vm: {Juggernaut.FakeVm, script}`.

  `script` is a function the fake VM calls, in its own process, with `{:start,
  peer_opts}` when it starts and with `{module, fun, args}` for each call. Its answer
  to the start is `:ok` (the VM runs) or `{:error, reason}` (it does not start). Its
  answer to a call is the call's value, or one of:

    * `{:fake_vm, :hang}` - no answer: the caller's deadline passes, the VM still answers
      later calls (a real peer runs a job in a process of its own);
    * `{:fake_vm, :die, reason}` - the VM exits with `reason` (a mutant that halts it);
    * `{:fake_vm, :raise, exception}` - the call raises `exception` in the caller, as
      `:peer.call/5` raises what the call raised in the peer.

  In the script, `timeout/0` is the caller's timeout for the call it is answering.

  What the script prints goes to the group leader of the process that started the VM
  (the worker's `Juggernaut.Pool.Output`), as a real peer relays its output. The script
  runs in the fake VM, so a test hears of calls by having it send them.
  """

  @behaviour Juggernaut.Pool.Vm

  @impl true
  def start(script, peer_opts) do
    caller = self()
    ref = make_ref()

    vm =
      spawn_link(fn ->
        case script.({:start, peer_opts}) do
          :ok ->
            send(caller, {ref, :started})
            loop(script)

          {:error, reason} ->
            send(caller, {ref, {:error, reason}})
        end
      end)

    receive do
      {^ref, :started} -> {:ok, vm}
      {^ref, {:error, reason}} -> {:error, {:start, reason}}
    end
  end

  defp loop(script) do
    receive do
      {:call, from, ref, {module, fun, args}, timeout} ->
        Process.put({__MODULE__, :timeout}, timeout)

        case script.({module, fun, args}) do
          {:fake_vm, :hang} -> :ok
          {:fake_vm, :die, reason} -> exit(reason)
          {:fake_vm, :raise, exception} -> send(from, {ref, {:raise, exception}})
          value -> send(from, {ref, {:ok, value}})
        end

        loop(script)

      :stop ->
        :ok
    end
  end

  @impl true
  def call(vm, module, fun, args, timeout) do
    ref = Process.monitor(vm)
    send(vm, {:call, self(), ref, {module, fun, args}, timeout})

    receive do
      {^ref, {:ok, value}} ->
        Process.demonitor(ref, [:flush])
        value

      {^ref, {:raise, exception}} ->
        Process.demonitor(ref, [:flush])
        raise exception

      {:DOWN, ^ref, :process, ^vm, reason} ->
        exit({reason, {:peer, :call, [vm, module, fun, args, timeout]}})
    after
      timeout ->
        Process.demonitor(ref, [:flush])
        exit({:timeout, {:peer, :call, [vm, module, fun, args, timeout]}})
    end
  end

  @doc "In a script, the caller's timeout for the call it is answering."
  def timeout, do: Process.get({__MODULE__, :timeout})

  @impl true
  def stop(vm) do
    ref = Process.monitor(vm)
    send(vm, :stop)

    receive do
      {:DOWN, ^ref, :process, ^vm, _reason} -> :ok
    end
  end
end
