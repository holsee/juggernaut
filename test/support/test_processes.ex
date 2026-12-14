defmodule Juggernaut.TestProcesses do
  @moduledoc """
  Clean-up of the processes a test starts that does not rest on the code under test
  (HOL-607). `setup {Juggernaut.TestProcesses, :reap_on_exit}` kills whatever the test left
  behind, however it ended: a `Juggernaut.Server` that refuses to stop, one the test never
  got a pid for, a job that waits for a word the test no longer sends. In a mutation run
  each such leftover cost a worker's restart.

  It looks at every process of the VM, so use it only in a test module with
  `async: false`.
  """

  @doc "A `setup` function: `reap/1` once the test is over."
  @spec reap_on_exit(map()) :: :ok
  def reap_on_exit(_context) do
    before = MapSet.delete(snapshot(), self())
    ExUnit.Callbacks.on_exit(fn -> reap(before) end)
  end

  @doc "The processes alive now."
  @spec snapshot() :: MapSet.t(pid())
  def snapshot, do: MapSet.new(Process.list())

  @doc """
  Kills the processes started since the snapshot `before` and waits for them to go. One
  whose line of parents leads to a process of `before` is the VM's or the test runner's
  and is left alone; the others descend from the test, also through a parent that is gone.
  """
  @spec reap(MapSet.t(pid())) :: :ok
  def reap(before) do
    case Enum.filter(Process.list(), &left_behind?(&1, before)) do
      [] ->
        :ok

      pids ->
        # All at once, so that none outlives its parent long enough to log its going.
        refs = Enum.map(pids, &Process.monitor/1)
        Enum.each(pids, &Process.exit(&1, :kill))
        Enum.each(refs, fn ref -> receive do: ({:DOWN, ^ref, _, _, _} -> :ok) end)
        reap(before)
    end
  end

  defp left_behind?(pid, _before) when node(pid) != node(), do: false

  defp left_behind?(pid, before) do
    not MapSet.member?(before, pid) and
      case Process.info(pid, :parent) do
        {:parent, :undefined} -> false
        {:parent, parent} -> left_behind?(parent, before)
        nil -> true
      end
  end
end
