defmodule Juggernaut.Peer.Health do
  @moduledoc """
  The health check a worker runs after every job (design notes §10.5, plan I18): a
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

  Lasting supervisors (the `lasting_supervisors` setting, `:lasting`) hold state that
  tests are meant to leave behind: a connection pool started on first use (Req's
  `Req.FinchSupervisor`), sessions a test starts and the app keeps. Everything in their
  subtrees (the processes, including those that name a subtree process among their
  `$ancestors`, their registered names, the ETS tables and ports they own, their
  children) is left out of the fingerprint, so it is never drift; the lasting supervisor
  itself is still watched (a restart is drift). `lasting_residue/2` reports a change in
  such a subtree instead, so that a survivor found on a worker holding it runs again on
  a fresh one.

  `check/3` compares again a few times, a little apart, before it reports drift: processes
  a test left can take a moment to exit after `ExUnit.run/1` returns. When there is
  drift, its last reason names the supervisors (registered at boot) the new state was
  created under, the candidates for `lasting_supervisors`.

  This module runs inside workers and is never mutated.
  """

  @type t :: %{
          registered: MapSet.t(atom()),
          named_tables: MapSet.t(atom()),
          tables: non_neg_integer(),
          logger: {atom(), [atom()]},
          sandbox_owners: non_neg_integer(),
          processes: non_neg_integer(),
          pids: MapSet.t(pid()),
          ports: non_neg_integer(),
          memory_modules: MapSet.t(module()),
          supervisors: %{[term()] => pid() | {:children, non_neg_integer()}}
        }

  @check_opts [attempts: 5, pause_ms: 20, lasting: []]

  # Dialyzer on Elixir 1.20 and OTP 29 reports a MapSet built here and passed on to MapSet
  # functions as a mismatch with its opaque type. The MapSets are used only through the MapSet
  # API, so these are false positives; only these functions are excused.
  @dialyzer {:no_opaque, fingerprint: 2, registered: 1, lasting_counts: 1}

  @doc """
  The fingerprint of the VM, with the supervision trees of `apps`, leaving out the
  subtrees of the `lasting` supervisors (registered names).
  """
  @spec fingerprint([atom()], [atom()]) :: t()
  def fingerprint(apps, lasting \\ []) do
    {roots, spared} = lasting_pids(lasting)
    tables = Enum.reject(:ets.all(), &MapSet.member?(spared, :ets.info(&1, :owner)))
    processes = Enum.reject(Process.list(), &MapSet.member?(spared, &1))

    %{
      registered: registered(spared),
      named_tables: tables |> Enum.filter(&is_atom/1) |> MapSet.new(),
      tables: length(tables),
      logger: {Logger.level(), Enum.sort(:logger.get_handler_ids())},
      sandbox_owners: Enum.count(processes, &sandbox_owner?/1),
      processes: length(processes),
      pids: MapSet.new(processes),
      ports: Enum.count(Port.list(), &(not MapSet.member?(spared, port_owner(&1)))),
      memory_modules: memory_modules(),
      supervisors: Map.new(Enum.flat_map(apps, &app_tree(&1, roots)))
    }
  end

  defp registered(spared) do
    for name <- Process.registered(),
        not MapSet.member?(spared, Process.whereis(name)),
        into: MapSet.new(),
        do: name
  end

  defp port_owner(port) do
    case Port.info(port, :connected) do
      {:connected, pid} -> pid
      nil -> nil
    end
  end

  @doc """
  Compares the fingerprint of now with `boot` until they agree, up to `attempts` times
  `pause_ms` apart, leaving out the `lasting` supervisors' subtrees; returns the drift
  reasons of the last comparison (`[]` when healthy), followed by where the new state
  lives when that can be told.
  """
  @spec check(t(), [atom()], keyword()) :: [String.t()]
  def check(boot, apps, opts \\ []) do
    opts = Keyword.merge(@check_opts, opts)

    case attempt(boot, apps, opts) do
      [] -> []
      reasons -> reasons ++ origin_hint(boot, apps, opts[:lasting])
    end
  end

  defp attempt(boot, apps, opts) do
    attempts = opts[:attempts]

    case drift(boot, fingerprint(apps, opts[:lasting])) do
      [] ->
        []

      reasons when attempts <= 1 ->
        reasons

      _reasons ->
        Process.sleep(opts[:pause_ms])
        attempt(boot, apps, Keyword.put(opts, :attempts, attempts - 1))
    end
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
    "supervision tree drifted at #{boot |> changed_paths(now) |> Enum.take(5) |> inspect()}"
  end

  defp changed_paths(boot, now) do
    for path <- Enum.uniq(Map.keys(boot) ++ Map.keys(now)),
        Map.get(boot, path) != Map.get(now, path),
        do: path
  end

  # The supervisors, registered at boot, that the drifted state was created under: the
  # first registered ancestor of each new named process, and the nearest registered
  # supervisor on each changed tree path. Lasting ones are already left out.
  defp origin_hint(boot, apps, lasting) do
    now = fingerprint(apps, lasting)

    from_names =
      for name <- MapSet.difference(now.registered, boot.registered),
          origin <- [name_origin(name, boot.registered)],
          origin != nil,
          do: origin

    from_tree =
      for path <- changed_paths(boot.supervisors, now.supervisors),
          origin <- [path_origin(path)],
          origin != nil,
          do: origin

    under =
      case Enum.uniq(Enum.sort(from_names ++ from_tree)) do
        [] ->
          []

        origins ->
          [
            "the new state is under #{inspect(origins)}: if tests are meant to leave it " <>
              "there, list them in :lasting_supervisors (.juggernaut.exs)"
          ]
      end

    new_processes(boot, now) ++ under
  end

  @new_shown 5

  # The processes alive now that were not at boot, each with how it started, so that a
  # growth in the count names what grew. The process running this check is left out: each
  # check runs in a process of its own (a `:peer` call), new since boot, and is no leak.
  defp new_processes(%{pids: at_boot}, now) do
    new = now.pids |> MapSet.difference(at_boot) |> MapSet.delete(self())

    case Enum.filter(new, &Process.alive?/1) do
      [] ->
        []

      pids ->
        shown = pids |> Enum.take(@new_shown) |> Enum.map(&describe/1)
        ["new processes (#{length(pids)}): " <> Enum.join(shown, "; ")]
    end
  end

  @doc """
  How the process `pid` started: its registered name, initial call (the one `proc_lib`
  records, when there is one), current function and ancestors.
  """
  @spec describe(pid()) :: String.t()
  def describe(pid) do
    case Process.info(pid, [:registered_name, :initial_call, :current_function, :dictionary]) do
      nil ->
        "#{inspect(pid)} (exited)"

      info ->
        dictionary = info[:dictionary]
        initial = Keyword.get(dictionary, :"$initial_call", info[:initial_call])

        name =
          if info[:registered_name] in [nil, []],
            do: "",
            else: " #{inspect(info[:registered_name])}"

        "#{inspect(pid)}#{name} started as #{inspect(initial)}, now in " <>
          "#{inspect(info[:current_function])}, ancestors " <>
          inspect(Keyword.get(dictionary, :"$ancestors", []))
    end
  end

  defp name_origin(name, boot_names) do
    name
    |> Process.whereis()
    |> ancestors()
    |> Enum.map(&ancestor_name/1)
    |> Enum.find(&(&1 != nil and MapSet.member?(boot_names, &1)))
  end

  defp ancestor_name(name) when is_atom(name), do: name

  defp ancestor_name(pid) when is_pid(pid) do
    case Process.info(pid, :registered_name) do
      {:registered_name, name} when is_atom(name) and name != [] -> name
      _none -> nil
    end
  end

  defp ancestor_name(_other), do: nil

  defp path_origin(path) do
    path
    |> Enum.drop(1)
    |> Enum.reverse()
    |> Enum.find(&(is_atom(&1) and is_pid(Process.whereis(&1))))
  end

  defp ancestors(nil), do: []

  defp ancestors(pid) do
    case Process.info(pid, :dictionary) do
      {:dictionary, dictionary} -> List.wrap(Keyword.get(dictionary, :"$ancestors", []))
      nil -> []
    end
  end

  @doc """
  The number of processes in each running `lasting` supervisor's subtree (the
  supervisor included), by name; one that is not running is left out.
  """
  @spec lasting_counts([atom()]) :: %{atom() => pos_integer()}
  def lasting_counts(lasting) do
    for name <- lasting, pid <- [Process.whereis(name)], is_pid(pid), into: %{} do
      {_roots, spared} = lasting_pids([name])
      {name, MapSet.size(spared) + 1}
    end
  end

  @doc """
  What changed in the `lasting` supervisors' subtrees since `boot` (`lasting_counts/1`),
  as readable reasons (`[]` when nothing). Each says why a survivor is rechecked on a fresh
  worker even so, and what it costs (HOL-197).
  """
  @spec lasting_residue(%{atom() => pos_integer()}, [atom()]) :: [String.t()]
  def lasting_residue(boot, lasting) do
    now = lasting_counts(lasting)

    for name <- lasting,
        Map.get(boot, name) != Map.get(now, name),
        do:
          "processes under lasting supervisor #{inspect(name)}: #{count(boot, name)} at boot, " <>
            "#{count(now, name)} now (a survivor is rechecked on a fresh worker by design, as " <>
            "such state can spare a mutant: one reboot per survivor; see lasting_supervisors)"
  end

  defp count(counts, name), do: Map.get(counts, name, 0)

  # The lasting supervisors' pids (`roots`), and every pid of their subtrees: their
  # supervised descendants, and any process naming one of those among its `$ancestors`.
  defp lasting_pids([]), do: {MapSet.new(), MapSet.new()}

  defp lasting_pids(lasting) do
    roots =
      for name <- lasting,
          pid <- [Process.whereis(name)],
          is_pid(pid),
          into: MapSet.new(),
          do: pid

    supervised = roots |> Enum.flat_map(&subtree/1) |> MapSet.new()
    spared = MapSet.union(supervised, descendants(supervised))
    {roots, MapSet.difference(spared, roots)}
  end

  defp subtree(pid) do
    children =
      for {_id, child, type, _modules} <- which_children(pid), is_pid(child) do
        if type == :supervisor, do: subtree(child), else: [child]
      end

    [pid | List.flatten(children)]
  end

  defp descendants(supervised) do
    for pid <- Process.list(),
        not MapSet.member?(supervised, pid),
        Enum.any?([parent(pid) | ancestors(pid)], &(ancestor_pid(&1) in supervised)),
        into: MapSet.new(),
        do: pid
  end

  # The spawning parent: a process spawned without `:proc_lib` has no `$ancestors`.
  defp parent(pid) do
    case Process.info(pid, :parent) do
      {:parent, parent} when is_pid(parent) -> parent
      _none -> nil
    end
  end

  defp ancestor_pid(pid) when is_pid(pid), do: pid
  defp ancestor_pid(name) when is_atom(name), do: Process.whereis(name)
  defp ancestor_pid(_other), do: nil

  defp sandbox_owner?(pid) do
    match?({:sql_sandbox_owner, _}, :proc_lib.get_label(pid))
  end

  # Modules compiled in memory (test modules, modules a test defines) are loaded with an
  # empty file name.
  defp memory_modules, do: for({module, []} <- :code.all_loaded(), into: MapSet.new(), do: module)

  defp app_tree(app, roots) do
    case :application_controller.get_master(app) do
      :undefined -> []
      master -> master |> :application_master.get_child() |> root_tree(app, roots)
    end
  end

  defp root_tree({pid, _module}, app, roots) when is_pid(pid), do: tree(pid, [app], roots)
  defp root_tree(_none, _app, _roots), do: []

  @doc false
  @spec tree(pid(), [term()], MapSet.t(pid())) ::
          [{[term()], pid() | {:children, non_neg_integer()}}]
  def tree(supervisor, path, roots \\ MapSet.new()) do
    children = which_children(supervisor)
    {anonymous, named} = Enum.split_with(children, &(elem(&1, 0) == :undefined))
    counted = if anonymous == [], do: [], else: [{path, {:children, length(anonymous)}}]
    counted ++ Enum.flat_map(named, &child(&1, path, roots))
  end

  defp child({id, pid, :supervisor, _modules}, path, roots) when is_pid(pid) do
    # A lasting supervisor is watched for a restart, never for its children.
    if MapSet.member?(roots, pid),
      do: [{path ++ [id], pid}],
      else: [{path ++ [id], pid} | tree(pid, path ++ [id], roots)]
  end

  defp child({id, pid, _type, _modules}, path, _roots), do: [{path ++ [id], pid}]

  defp which_children(supervisor) do
    Supervisor.which_children(supervisor)
  catch
    :exit, _reason -> []
  end
end
