defmodule Juggernaut.Peer.Snapshot do
  @moduledoc """
  The state a job may change and a worker puts back after it (design notes §10.5, plan
  I18): the environment of every loaded application, the OS environment, and the
  `:persistent_term` keys the project owns.

  `take/1` records it once, after boot; `restore/1` compares the live state with it and
  writes only what differs, so a job that changed nothing costs no writes (a
  `persistent_term` write starts a global GC, `docs/dependencies/code-loading.md`).
  Values a job changed are set back, keys it added are deleted, keys it deleted come
  back.

  A module a job loaded from memory (no file on disk: a module a test defines, a fixture
  a test compiles into the VM, the `:elixir_compiler_N` modules `Code` leaves loaded) is
  deleted and purged, so it neither reaches the next job nor reads as drift in
  `Juggernaut.Peer.Health` (a suite that defines modules would otherwise recycle every
  worker after every job). A file a job required (`Code.require_file/2`) is unrequired, so
  a later job that requires it compiles it again instead of loading nothing. A module of
  the boot set that a job removed is not put back: the health check reports it.

  A `persistent_term` key is the project's when it is one of the `owners` atoms (the
  project's application names and modules) or a tuple whose first element is one. Other
  keys belong to libraries (`telemetry`, Elixir itself) or to Juggernaut and are never
  touched: `take/1` drops the worker-side harness modules (`harness/0`) from the owners,
  so when the project is Juggernaut itself a restore never erases the boot state that
  `Juggernaut.Peer.Boot` writes after the snapshot.

  ETS tables of the project (owned by a process of one of `apps` that runs one of the
  `owners` modules, or by the application's start process) are recorded with their
  contents; a library process in the app's tree (Ecto's pool queue, a `Registry`
  partition) owns state its library manages, which is left out. After a job, a public table whose
  contents differ is put back as it was at boot (every object deleted, the boot objects
  inserted again): a memo a test filled, or a wrong value a mutant wrote, never reaches
  the next job. A protected table can be written only by its owner, so it is not put
  back; nor is the state of a project server (a worker of the apps' supervision trees
  whose module is one of `owners`, read with `:sys.get_state/2`), which may hold pids,
  refs and timers. `residue/1` names what of either differs from boot, so that the
  controller runs a survivor found on such a worker again on a fresh one
  (`Juggernaut.Runner`). Private tables cannot be read and are left out (a known limit).

  A server whose module is one of the `lasting` modules (the `lasting_servers` setting) is
  not recorded, so its state is never residue: the project says that what tests leave
  there is never read by a later test (state keyed by each test's own fresh ids, a debug
  ring). A memo must not be listed: a value it kept could spare a mutant.

  This module runs inside workers and is never mutated.
  """

  @type t :: %{
          app_env: %{atom() => %{atom() => term()}},
          os_env: %{String.t() => String.t()},
          owners: MapSet.t(atom()),
          terms: %{term() => term()},
          modules: MapSet.t(module()),
          required: MapSet.t(Path.t()),
          tables: %{:ets.table() => table()},
          servers: %{pid() => {module(), term()}}
        }

  @typedoc "An application's ETS table at boot: its protection and its objects, sorted."
  @type table :: %{protection: :public | :protected, objects: [tuple()]}

  @state_timeout_ms 200

  @harness [
    Juggernaut.Peer.Boot,
    Juggernaut.Peer.Footprint,
    Juggernaut.Peer.Formatter,
    Juggernaut.Peer.Health,
    Juggernaut.Peer.Runner,
    Juggernaut.Peer.Snapshot,
    Juggernaut.Peer.Switch
  ]

  @type restored :: %{
          app_env: [{atom(), atom()}],
          os_env: [String.t()],
          terms: [term()],
          modules: [module()],
          required: [Path.t()],
          tables: [atom() | :ets.tid()]
        }

  @doc """
  Records the state. `owners` are the atoms whose `persistent_term` keys are put back
  and whose modules' servers are watched, but for the servers of the `lasting` modules;
  `apps` the applications whose ETS tables and supervision trees are recorded.
  """
  @spec take([atom()], [atom()], [module()]) :: t()
  def take(owners, apps \\ [], lasting \\ []) do
    owners = owners |> MapSet.new() |> MapSet.difference(MapSet.new(@harness))

    %{
      app_env: app_env(),
      os_env: System.get_env(),
      owners: owners,
      terms: terms(owners),
      modules: memory_modules(),
      required: MapSet.new(Code.required_files()),
      tables: tables(apps, owners),
      servers: servers(apps, MapSet.difference(owners, MapSet.new(lasting)))
    }
  end

  @doc "Puts back what differs from `snapshot` and returns what it put back."
  @spec restore(t()) :: restored()
  def restore(snapshot) do
    %{
      app_env: restore_app_env(snapshot.app_env, app_env()),
      os_env: restore_os_env(snapshot.os_env, System.get_env()),
      terms: restore_terms(snapshot.terms, terms(snapshot.owners)),
      modules: restore_modules(snapshot.modules, memory_modules()),
      required: restore_required(snapshot.required),
      tables: restore_tables(snapshot.tables)
    }
  end

  @doc """
  What differs from `snapshot` that `restore/1` does not put back, as readable reasons
  (`[]` when nothing): an application's ETS table whose contents changed, and a project
  server whose state changed or could not be read in time. A table or server gone since
  boot is left to `Juggernaut.Peer.Health`.
  """
  @spec residue(t()) :: [String.t()]
  def residue(snapshot),
    do: Enum.sort(table_residue(snapshot.tables)) ++ Enum.sort(server_residue(snapshot.servers))

  defp table_residue(tables) do
    for {table, boot} <- tables,
        now <- [objects(table)],
        now not in [nil, boot.objects],
        do: "ETS table #{inspect(table_name(table))} (#{boot.protection}) differs from boot"
  end

  defp server_residue(servers) do
    for {pid, {module, boot}} <- servers,
        now <- [server_state(pid)],
        now not in [:gone, {:ok, boot}],
        do: "the state of #{inspect(module)} #{server_change(now)}"
  end

  defp server_change(:timeout), do: "could not be read"
  defp server_change({:ok, _state}), do: "differs from boot"

  # The applications' tables that can be read: public and protected ones.
  defp tables(apps, owners) do
    apps = MapSet.new(apps)

    for table <- :ets.all(),
        app_table?(table, apps, owners),
        protection <- [:ets.info(table, :protection)],
        protection in [:public, :protected],
        objects <- [objects(table)],
        objects != nil,
        into: %{},
        do: {table, %{protection: protection, objects: objects}}
  end

  # A table of the project: its owner is a process of one of `apps` that runs the
  # project's code (its initial-call module is one of `owners`) or is the application's
  # start process. A library's process in the app's tree (Ecto's pool queue, a Registry
  # partition) owns state the library manages, which is neither a memo nor ours to put
  # back.
  defp app_table?(table, apps, owners) do
    case :ets.info(table, :owner) do
      owner when is_pid(owner) -> owner_app(owner) in apps and project_code?(owner, owners)
      :undefined -> false
    end
  end

  # The start process (it runs `Application.start/2`, then stays to hold the top
  # supervisor) is spawned by `:application_master` with a plain `spawn_link`, so it has
  # no `$initial_call` for `:proc_lib.translate_initial_call/1` to read: only the VM's
  # own initial call names it.
  defp project_code?(owner, owners) do
    start_process?(owner) or
      MapSet.member?(owners, owner |> :proc_lib.translate_initial_call() |> elem(0))
  end

  defp start_process?(owner),
    do: Process.info(owner, :initial_call) == {:initial_call, {:application_master, :start_it, 4}}

  defp owner_app(owner) do
    case :application.get_application(owner) do
      {:ok, app} -> app
      :undefined -> nil
    end
  end

  # Sorted, so that tables equal in contents compare equal whatever their history; nil
  # for a table that is gone.
  defp objects(table) do
    table |> :ets.tab2list() |> Enum.sort()
  rescue
    ArgumentError -> nil
  end

  defp table_name(table) do
    case :ets.info(table, :name) do
      :undefined -> table
      name -> name
    end
  end

  defp restore_tables(tables) do
    for {table, %{protection: :public, objects: wanted}} <- tables,
        now <- [objects(table)],
        now not in [nil, wanted] do
      :ets.delete_all_objects(table)
      :ets.insert(table, wanted)
      table_name(table)
    end
  end

  # The project's servers: the workers of the apps' supervision trees whose module (the
  # one `:proc_lib` started them with) is one of `owners`, with their state.
  defp servers(apps, owners) do
    for app <- apps,
        pid <- app_workers(app),
        {module, _fun, _arity} <- [:proc_lib.translate_initial_call(pid)],
        MapSet.member?(owners, module),
        {:ok, state} <- [server_state(pid)],
        into: %{},
        do: {pid, {module, state}}
  end

  defp app_workers(app) do
    case :application_controller.get_master(app) do
      :undefined -> []
      master -> master |> :application_master.get_child() |> root_workers()
    end
  end

  defp root_workers({pid, _module}) when is_pid(pid), do: workers(pid)
  defp root_workers(_none), do: []

  defp workers(supervisor) do
    supervisor
    |> which_children()
    |> Enum.flat_map(fn
      {_id, pid, :supervisor, _modules} when is_pid(pid) -> workers(pid)
      {_id, pid, :worker, _modules} when is_pid(pid) -> [pid]
      _not_running -> []
    end)
  end

  defp which_children(supervisor) do
    Supervisor.which_children(supervisor)
  catch
    :exit, _reason -> []
  end

  @doc """
  The state of the server `pid`: `{:ok, state}`, `:timeout` when it did not answer
  within #{@state_timeout_ms} ms (or is not a `:sys` process), `:gone` when it is dead.
  """
  @spec server_state(pid()) :: {:ok, term()} | :timeout | :gone
  def server_state(pid) do
    {:ok, :sys.get_state(pid, @state_timeout_ms)}
  catch
    :exit, _reason -> if Process.alive?(pid), do: :timeout, else: :gone
  end

  @doc "The worker-side modules whose `persistent_term` keys are Juggernaut's, never owned."
  @spec harness() :: [module()]
  def harness, do: @harness

  @doc "Whether the `persistent_term` key `key` belongs to one of `owners`."
  @spec owned?(term(), MapSet.t(atom())) :: boolean()
  def owned?(key, owners) when is_atom(key), do: MapSet.member?(owners, key)

  def owned?(key, owners) when is_tuple(key) and tuple_size(key) > 0,
    do: owned?(elem(key, 0), owners)

  def owned?(_key, _owners), do: false

  @doc """
  The changes that turn `now` into `wanted`: `{:put, key, value}` for a key missing or
  different in `now`, `{:delete, key}` for a key only in `now`, sorted by key.
  """
  @spec changes(map(), map()) :: [{:put, term(), term()} | {:delete, term()}]
  def changes(wanted, now) do
    puts =
      for {key, value} <- wanted, Map.fetch(now, key) !== {:ok, value}, do: {:put, key, value}

    deletes = for {key, _value} <- now, not Map.has_key?(wanted, key), do: {:delete, key}
    Enum.sort_by(puts ++ deletes, &elem(&1, 1))
  end

  defp app_env do
    Map.new(Application.loaded_applications(), fn {app, _description, _vsn} ->
      {app, Map.new(Application.get_all_env(app))}
    end)
  end

  # Applications loaded during the job keep their environment: they were not there to
  # record, and the health check reports the loaded-module drift.
  defp restore_app_env(wanted, now) do
    for {app, env} <- wanted,
        change <- changes(env, Map.get(now, app, %{})) do
      apply_app_env(app, change)
    end
  end

  defp apply_app_env(app, {:put, key, value}) do
    Application.put_env(app, key, value, persistent: true)
    {app, key}
  end

  defp apply_app_env(app, {:delete, key}) do
    Application.delete_env(app, key, persistent: true)
    {app, key}
  end

  defp restore_os_env(wanted, now) do
    for change <- changes(wanted, now), do: apply_os_env(change)
  end

  defp apply_os_env({:put, name, value}) do
    System.put_env(name, value)
    name
  end

  defp apply_os_env({:delete, name}) do
    System.delete_env(name)
    name
  end

  defp terms(owners) do
    for {key, value} <- :persistent_term.get(), owned?(key, owners), into: %{}, do: {key, value}
  end

  defp restore_terms(wanted, now) do
    for change <- changes(wanted, now), do: apply_term(change)
  end

  defp apply_term({:put, key, value}) do
    :persistent_term.put(key, value)
    key
  end

  defp apply_term({:delete, key}) do
    :persistent_term.erase(key)
    key
  end

  # Modules compiled in memory are loaded with an empty file name (as in
  # `Juggernaut.Peer.Health`).
  defp memory_modules, do: for({module, []} <- :code.all_loaded(), into: MapSet.new(), do: module)

  # A file a job required (`Code.require_file/2`) is forgotten, so that requiring it again
  # in a later job compiles it again: its modules were deleted above, and a file still
  # listed would load nothing.
  defp restore_required(wanted) do
    added = Code.required_files() |> MapSet.new() |> MapSet.difference(wanted) |> Enum.sort()
    if added != [], do: Code.unrequire_files(added)
    added
  end

  defp restore_modules(wanted, now) do
    for module <- now |> MapSet.difference(wanted) |> Enum.sort() do
      # Old code first, so that the delete has a slot to move the current code into.
      :code.purge(module)
      :code.delete(module)
      :code.purge(module)
      module
    end
  end
end
