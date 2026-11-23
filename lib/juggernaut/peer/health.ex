defmodule Juggernaut.Peer.Health do
  @moduledoc """
  The health check a worker runs after every job (`DESIGN.md` §10.5, plan I18): a
  fingerprint of the VM's shared state taken after boot, compared with one taken after
  the job. Any difference is drift, and the worker is recycled after it reports the
  job's result, so one job's leftovers never reach the next.

  The fingerprint holds:

    * registered process names;
    * named ETS tables, and the number of ETS tables;
    * the Logger level and handler ids;
    * Ecto SQL sandbox owner processes left alive (labelled `{:sql_sandbox_owner, _}`);
    * the process and port counts;
    * modules loaded from memory (no file on disk), as tests define them;
    * the supervision trees of the project's applications: each child with an id and
      its pid (a new pid is a restart), and the child count of supervisors whose children
      have no id (`DynamicSupervisor`).

  `check/3` compares again a few times, a little apart, before it reports drift: processes
  a test left can take a moment to exit after `ExUnit.run/1` returns.

  This module runs inside workers and is never mutated.
  """

  @type t :: %{
          registered: MapSet.t(atom()),
          named_tables: MapSet.t(atom()),
          tables: non_neg_integer(),
          logger: {atom(), [atom()]},
          sandbox_owners: non_neg_integer(),
          processes: non_neg_integer(),
          ports: non_neg_integer(),
          memory_modules: MapSet.t(module()),
          supervisors: %{[term()] => pid() | {:children, non_neg_integer()}}
        }

  @check_opts [attempts: 5, pause_ms: 20]

  @doc "The fingerprint of the VM, with the supervision trees of `apps`."
  @spec fingerprint([atom()]) :: t()
  def fingerprint(apps) do
    tables = :ets.all()

    %{
      registered: MapSet.new(Process.registered()),
      named_tables: tables |> Enum.filter(&is_atom/1) |> MapSet.new(),
      tables: length(tables),
      logger: {Logger.level(), Enum.sort(:logger.get_handler_ids())},
      sandbox_owners: Enum.count(Process.list(), &sandbox_owner?/1),
      processes: :erlang.system_info(:process_count),
      ports: length(Port.list()),
      memory_modules: memory_modules(),
      supervisors: Map.new(Enum.flat_map(apps, &app_tree/1))
    }
  end

  @doc """
  Compares the fingerprint of now with `boot` until they agree, up to `attempts` times
  `pause_ms` apart; returns the drift reasons of the last comparison (`[]` when healthy).
  """
  @spec check(t(), [atom()], keyword()) :: [String.t()]
  def check(boot, apps, opts \\ []) do
    opts = Keyword.merge(@check_opts, opts)
    attempt(boot, apps, opts[:attempts], opts[:pause_ms])
  end

  defp attempt(boot, apps, attempts, pause_ms) do
    case drift(boot, fingerprint(apps)) do
      [] -> []
      reasons when attempts <= 1 -> reasons
      _reasons -> pause_then(fn -> attempt(boot, apps, attempts - 1, pause_ms) end, pause_ms)
    end
  end

  defp pause_then(fun, pause_ms) do
    Process.sleep(pause_ms)
    fun.()
  end

  @doc "The differences between two fingerprints, as readable reasons (`[]` when none)."
  @spec drift(t(), t()) :: [String.t()]
  def drift(boot, now) do
    Enum.reject(
      [
        set_drift("registered names", boot.registered, now.registered),
        set_drift("named ETS tables", boot.named_tables, now.named_tables),
        growth("ETS tables", boot.tables, now.tables),
        value_drift("Logger level and handlers", boot.logger, now.logger),
        growth("Ecto sandbox owners", boot.sandbox_owners, now.sandbox_owners),
        growth("processes", boot.processes, now.processes),
        growth("ports", boot.ports, now.ports),
        set_drift("modules loaded from memory", boot.memory_modules, now.memory_modules),
        supervisor_drift(boot.supervisors, now.supervisors)
      ],
      &is_nil/1
    )
  end

  defp set_drift(what, boot, now) do
    added = MapSet.difference(now, boot)
    removed = MapSet.difference(boot, now)

    if MapSet.size(added) + MapSet.size(removed) > 0,
      do: "#{what} drifted: added #{listed(added)}, removed #{listed(removed)}"
  end

  defp listed(set), do: set |> Enum.sort() |> Enum.take(5) |> inspect()

  # Counts may fall (a port or process of the boot closing later); only growth leaks.
  defp growth(what, boot, now) when now > boot, do: "#{what} grew: #{boot} after boot, #{now} now"
  defp growth(_what, _boot, _now), do: nil

  defp value_drift(_what, same, same), do: nil
  defp value_drift(what, boot, now), do: "#{what} drifted: #{inspect(boot)} to #{inspect(now)}"

  defp supervisor_drift(same, same), do: nil

  defp supervisor_drift(boot, now) do
    changed =
      for path <- Enum.uniq(Map.keys(boot) ++ Map.keys(now)),
          Map.get(boot, path) != Map.get(now, path),
          do: path

    "supervision tree drifted at #{changed |> Enum.sort() |> Enum.take(5) |> inspect()}"
  end

  defp sandbox_owner?(pid) do
    match?({:sql_sandbox_owner, _}, :proc_lib.get_label(pid))
  end

  # Modules compiled in memory (test modules, modules a test defines) are loaded with an
  # empty file name.
  defp memory_modules, do: for({module, []} <- :code.all_loaded(), into: MapSet.new(), do: module)

  defp app_tree(app) do
    case :application_controller.get_master(app) do
      :undefined -> []
      master -> master |> :application_master.get_child() |> root_tree(app)
    end
  end

  defp root_tree({pid, _module}, app) when is_pid(pid), do: tree(pid, [app])
  defp root_tree(_none, _app), do: []

  @doc false
  @spec tree(pid(), [term()]) :: [{[term()], pid() | {:children, non_neg_integer()}}]
  def tree(supervisor, path) do
    children = which_children(supervisor)
    {anonymous, named} = Enum.split_with(children, &(elem(&1, 0) == :undefined))
    counted = if anonymous == [], do: [], else: [{path, {:children, length(anonymous)}}]
    counted ++ Enum.flat_map(named, &child(&1, path))
  end

  defp child({id, pid, :supervisor, _modules}, path) when is_pid(pid),
    do: [{path ++ [id], pid} | tree(pid, path ++ [id])]

  defp child({id, pid, _type, _modules}, path), do: [{path ++ [id], pid}]

  defp which_children(supervisor) do
    Supervisor.which_children(supervisor)
  catch
    :exit, _reason -> []
  end
end
