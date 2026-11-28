defmodule Juggernaut.Peer.Recorder do
  @moduledoc """
  The coverage recorder of a worker (design notes §10.5): which sites run, and on behalf of
  which test.

  A metamutant site in probe mode (`Juggernaut.Peer.Switch.probe/0`) calls `hit/1` with
  its first switch, in whatever process runs it. The recorder stores `{site, label}` once
  in an ETS set, where the label says what the hit is owed to:

    * `:boot` - the app was starting (or the test helpers loading): `arm_boot/0` up to
      `take_boot/0`. Such a site goes to the boot lane (§10.8);
    * `{:test, {module, name}}` - a test, found from the hitting process;
    * `:job` - a process of the running job that no test owns: a `setup_all` process, an
      `on_exit` runner, or a process one of them started. The probe runs one test file
      per job, so the controller reads `:job` as that whole file;
    * `{:none, {kind, who}}` - no test and not the job: a process of the app serving a
      cast, a timer or another message, or a call from a process no test owns. `kind` is
      `:call`, `:cast`, `:info` or `:process`, `who` names the process.

  Labels are resolved from process provenance, never from time windows:

    1. the process's own label: ExUnit labels each test process `{module, name}`
       (`Process.set_label/1`), and a label counts only when `module` is a test module;
    2. the processes it acts for, walked in order: the caller of the GenServer call it is
       serving (`$juggernaut_from`, set by `debug/3`, the `:sys` debug function
       `start_job/1` installs on the app's GenServers), its `$callers` (set by `Task`),
       its `$ancestors` (set by `proc_lib`) and its spawning parent (`Process.info/2`
       `:parent`). Each pid reached is resolved through its own `$callers`, `$ancestors`
       and parent, never through its served caller: a server's `$juggernaut_from` names
       the caller it serves now, not the one it served when it started a helper, so
       following it from another process would owe a hit to whichever test called last.
       A process related to a server only by spawning (a helper, a `Task` the server
       starts) is therefore unattributed unless its own `$callers` reach a test.
       Reaching the job's own process (the one running `ExUnit.run/1`) gives `:job`;
    3. otherwise `{:none, reason}`.

  A dead pid ends its branch of the walk (its links cannot be read), so a process that
  outlives the test that started it is unattributed: the conservative answer, since its
  site then runs the whole suite. The walk's answer is kept in the process dictionary
  until the process's `$callers`, served caller or message kind changes, or the process
  that gave the label dies; a test process's own label is read on every hit.

  This module runs inside workers and is never mutated. Nothing here raises into a
  metamutant: a failed record is dropped.
  """

  @table :juggernaut_coverage
  @phase {__MODULE__, :phase}
  @holder {__MODULE__, :holder}
  @installed {__MODULE__, :installed}
  @memo :"$juggernaut_label"
  @from :"$juggernaut_from"
  @kind :"$juggernaut_in"
  @max_visits 64

  @type label ::
          :boot
          | :job
          | {:test, {module(), atom()}}
          | {:none, {:call | :cast | :info | :process, String.t()}}

  @doc """
  Creates the hit table, owned by a process of its own that lives as long as the VM (a
  `:peer` call runs in a process that exits when the call returns), or empties it.
  """
  @spec arm() :: :ok
  def arm do
    case :ets.whereis(@table) do
      :undefined -> start_holder()
      _table -> :ets.delete_all_objects(@table)
    end

    :ok
  end

  defp start_holder do
    parent = self()

    holder =
      spawn(fn ->
        :ets.new(@table, [:named_table, :public, :set, write_concurrency: true])
        send(parent, {@holder, self()})
        hold()
      end)

    receive do
      {@holder, ^holder} -> :persistent_term.put(@holder, holder)
    end
  end

  defp hold do
    receive do
      :stop -> :ok
    end
  end

  @doc "Stops recording and removes the hit table (for tests)."
  @spec disarm() :: :ok
  def disarm do
    :persistent_term.put(@phase, :off)

    case :persistent_term.get(@holder, nil) do
      nil -> :ok
      holder -> stop_holder(holder)
    end
  end

  defp stop_holder(holder) do
    ref = Process.monitor(holder)
    send(holder, :stop)

    receive do
      {:DOWN, ^ref, :process, ^holder, _reason} -> :persistent_term.erase(@holder)
    end

    :ok
  end

  @doc "Records every hit as `:boot` from now until `take_boot/0`."
  @spec arm_boot() :: :ok
  def arm_boot do
    arm()
    :persistent_term.put(@phase, :boot)
  end

  @doc "Stops boot recording: the sites hit since `arm_boot/0`, sorted; the table is emptied."
  @spec take_boot() :: [pos_integer()]
  def take_boot do
    :persistent_term.put(@phase, :off)
    hits = take()
    hits |> Enum.map(&elem(&1, 0)) |> Enum.uniq() |> Enum.sort()
  end

  @doc """
  Starts a probe job run by `root` (the process that calls `ExUnit.run/1`): empties the
  table and installs `debug/3` on every GenServer of `apps`' supervision trees.
  """
  @spec start_job(pid(), [atom()]) :: :ok
  def start_job(root, apps) do
    arm()
    :persistent_term.put(@installed, [])
    apps |> Enum.flat_map(&app_processes/1) |> watch()
    :persistent_term.put(@phase, {:job, root})
  end

  @doc """
  Installs `debug/3` on each of `pids` that is an idle `gen_server` or `gen_statem`, until
  `finish_job/0`; returns those it was installed on.
  """
  @spec watch([pid()]) :: [pid()]
  def watch(pids) do
    installed = Enum.filter(pids, &install/1)
    :persistent_term.put(@installed, installed ++ :persistent_term.get(@installed, []))
    installed
  end

  @doc """
  Ends the probe job: removes the debug functions and returns the job's `{site, label}`
  pairs, sorted; the table is emptied.
  """
  @spec finish_job() :: [{pos_integer(), label()}]
  def finish_job do
    :persistent_term.put(@phase, :off)
    @installed |> :persistent_term.get([]) |> Enum.each(&uninstall/1)
    :persistent_term.put(@installed, [])
    Enum.sort(take())
  end

  defp take do
    case :ets.whereis(@table) do
      :undefined ->
        []

      _table ->
        hits = for {pair} <- :ets.tab2list(@table), do: pair
        :ets.delete_all_objects(@table)
        hits
    end
  end

  @doc "Records a hit on `site` with the label of the calling process (see the module doc)."
  @spec hit(pos_integer()) :: :ok
  def hit(site) do
    case :persistent_term.get(@phase, :off) do
      :off -> :ok
      :boot -> insert(site, :boot)
      {:job, root} -> insert(site, label(root))
    end
  end

  defp insert(site, label) do
    :ets.insert(@table, {{site, label}})
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "The label of the calling process in a job run by `root`."
  @spec label(pid()) :: label()
  def label(root) do
    case test_label(Process.get(:"$process_label")) do
      nil -> remembered(root)
      label -> {:test, label}
    end
  end

  defp remembered(root) do
    key = {root, Process.get(:"$callers"), Process.get(@from), Process.get(@kind)}

    case Process.get(@memo) do
      {^key, witness, label} when witness == nil or witness == root -> label
      {^key, witness, label} -> if Process.alive?(witness), do: label, else: resolve(key, root)
      _other -> resolve(key, root)
    end
  end

  defp resolve(key, root) do
    {witness, label} =
      case walk(own_links(), root, MapSet.new([self()]), @max_visits) do
        nil -> {nil, {:none, reason()}}
        found -> found
      end

    Process.put(@memo, {key, witness, label})
    label
  end

  defp own_links do
    List.wrap(Process.get(@from)) ++
      List.wrap(Process.get(:"$callers")) ++
      List.wrap(Process.get(:"$ancestors")) ++ parent(self())
  end

  # Depth first, in link order, each pid once, at most `budget` pids.
  defp walk([], _root, _visited, _budget), do: nil
  defp walk(_pids, _root, _visited, 0), do: nil
  defp walk([root | _rest], root, _visited, _budget), do: {root, :job}

  defp walk([pid | rest], root, visited, budget) do
    if local_pid?(pid) and not MapSet.member?(visited, pid),
      do: visit(pid, rest, root, MapSet.put(visited, pid), budget - 1),
      else: walk(rest, root, visited, budget)
  end

  defp visit(pid, rest, root, visited, budget) do
    case test_label(:proc_lib.get_label(pid)) do
      nil -> walk(links(pid) ++ rest, root, visited, budget)
      label -> {pid, {:test, label}}
    end
  end

  defp local_pid?(pid), do: is_pid(pid) and node(pid) == node()

  @doc """
  The processes another process `pid` acts for, as the walk follows them: its
  `$callers`, `$ancestors` and parent. Its served caller (`$juggernaut_from`) is left
  out: only the server's own process follows it, while it serves that call.
  """
  @spec links(pid()) :: [pid()]
  def links(pid) do
    List.wrap(dictionary(pid, :"$callers")) ++
      List.wrap(dictionary(pid, :"$ancestors")) ++ parent(pid)
  end

  defp dictionary(pid, key) do
    case Process.info(pid, {:dictionary, key}) do
      {{:dictionary, ^key}, :undefined} -> nil
      {{:dictionary, ^key}, value} -> value
      nil -> nil
    end
  end

  defp parent(pid) do
    case Process.info(pid, :parent) do
      {:parent, parent} when is_pid(parent) -> [parent]
      _none -> []
    end
  end

  @doc "`{module, name}` when `label` is an ExUnit test's label, else `nil`."
  @spec test_label(term()) :: {module(), atom()} | nil
  def test_label({module, name} = label) when is_atom(module) and is_atom(name) do
    if function_exported?(module, :__ex_unit__, 0), do: label
  end

  def test_label(_label), do: nil

  defp reason do
    who = name(self())

    case Process.get(@kind) do
      nil -> {:process, who}
      kind -> {kind, who}
    end
  end

  @doc "A short name for `pid`: its registered name, else its initial call."
  @spec name(pid()) :: String.t()
  def name(pid) do
    case Process.info(pid, :registered_name) do
      {:registered_name, name} when is_atom(name) -> inspect(name)
      _unnamed -> initial_call(pid)
    end
  end

  defp initial_call(pid) do
    case :proc_lib.initial_call(pid) do
      {module, function, args} -> Exception.format_mfa(module, function, length(args))
      false -> "a process"
    end
  end

  @doc """
  The `:sys` debug function installed on the app's GenServers during a probe job. It runs
  in the server's process before each incoming message is handled and records, in that
  process's dictionary, the caller of a call (`$juggernaut_from`) and the kind of
  message (`$juggernaut_in`): `:call`, `:cast` or `:info`. Other events are left alone.
  """
  @spec debug(term(), term(), term()) :: term()
  def debug(state, {:in, {:"$gen_call", {caller, _tag}, _request}}, _name),
    do: serving(state, caller, :call)

  def debug(state, {:in, {{:call, {caller, _tag}}, _request}}, _name),
    do: serving(state, caller, :call)

  def debug(state, {:in, {:"$gen_cast", _request}}, _name), do: serving(state, nil, :cast)
  def debug(state, {:in, {:cast, _request}}, _name), do: serving(state, nil, :cast)
  def debug(state, {:in, _message}, _name), do: serving(state, nil, :info)
  def debug(state, _event, _name), do: state

  defp serving(state, caller, kind) do
    Process.put(@from, caller)
    Process.put(@kind, kind)
    state
  end

  @doc """
  The processes of `app`'s supervision tree that are not supervisors (named or
  anonymous children), found from its application master.
  """
  @spec app_processes(atom()) :: [pid()]
  def app_processes(app) do
    case :application_controller.get_master(app) do
      :undefined -> []
      master -> master |> :application_master.get_child() |> root_processes()
    end
  end

  defp root_processes({pid, _module}) when is_pid(pid), do: tree_processes(pid)
  defp root_processes(_none), do: []

  defp tree_processes(supervisor) do
    supervisor
    |> which_children()
    |> Enum.flat_map(fn
      {_id, pid, :supervisor, _modules} when is_pid(pid) -> tree_processes(pid)
      {_id, pid, :worker, _modules} when is_pid(pid) -> [pid]
      _restarting -> []
    end)
  end

  defp which_children(supervisor) do
    Supervisor.which_children(supervisor)
  catch
    :exit, _reason -> []
  end

  # Only an idle `gen_server` or `gen_statem` answers `:sys` at once; a `Task` or another
  # process would make the install wait for its timeout.
  defp install(pid) do
    case Process.info(pid, :current_function) do
      {:current_function, {module, _function, _arity}}
      when module in [:gen_server, :gen_statem] ->
        :sys.install(pid, {__MODULE__, &__MODULE__.debug/3, nil}, 1_000) == :ok

      _other ->
        false
    end
  catch
    :exit, _reason -> false
  end

  defp uninstall(pid) do
    :sys.remove(pid, __MODULE__, 1_000)
  catch
    :exit, _reason -> :ok
  end
end
