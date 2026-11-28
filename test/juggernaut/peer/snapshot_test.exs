defmodule Juggernaut.Peer.SnapshotTest do
  # Snapshot.restore/1 puts back the whole VM's application and OS environment, so this
  # module never runs alongside others.
  use Juggernaut.UnitCase, async: false

  @moduletag capture_log: true

  # Drives the worker-side harness (switch, recorder, snapshot) that a mutation worker
  # runs on: left out of Juggernaut's own mutation runs (test_helper.exs).
  @moduletag :harness

  alias Juggernaut.Peer.Snapshot

  @owned {Juggernaut.Peer.SnapshotTest, :cached}
  @library {:jg_snapshot_library, :key}

  setup do
    on_exit(fn ->
      Enum.each([@owned, @library, Juggernaut.Peer.SnapshotTest], &:persistent_term.erase/1)
      System.delete_env("JG_SNAPSHOT_ADDED")
      System.delete_env("JG_SNAPSHOT_KEPT")
    end)
  end

  test "owned?/2 takes owner atoms and tuples led by one" do
    owners = MapSet.new([:my_app, MyApp.Cache])
    assert Snapshot.owned?(:my_app, owners)
    assert Snapshot.owned?({MyApp.Cache, :key}, owners)
    assert Snapshot.owned?({:my_app, :a, :b}, owners)
    refute Snapshot.owned?({:telemetry, :handlers}, owners)
    refute Snapshot.owned?(:other, owners)
    refute Snapshot.owned?({}, owners)
    refute Snapshot.owned?("my_app", owners)
  end

  test "changes/2 puts back changed and missing keys and deletes added ones, by key" do
    assert Snapshot.changes(%{a: 1, b: 2, c: 3}, %{a: 1, b: 20, d: 4}) ==
             [{:put, :b, 2}, {:put, :c, 3}, {:delete, :d}]

    assert Snapshot.changes(%{a: 1}, %{a: 1}) == []
    # 1 and 1.0 are different values.
    assert Snapshot.changes(%{a: 1}, %{a: 1.0}) == [{:put, :a, 1}]
  end

  test "restore/1 puts back app env, OS env and owned persistent terms, and nothing else" do
    Application.put_env(:juggernaut, :jg_snapshot_changed, :before)
    System.put_env("JG_SNAPSHOT_KEPT", "before")
    :persistent_term.put(@owned, :before)
    snapshot = Snapshot.take([Juggernaut.Peer.SnapshotTest])

    assert Snapshot.restore(snapshot) == %{
             app_env: [],
             os_env: [],
             terms: [],
             modules: [],
             required: [],
             tables: []
           }

    Application.put_env(:juggernaut, :jg_snapshot_changed, :during)
    Application.put_env(:juggernaut, :jg_snapshot_added, :during)
    System.put_env("JG_SNAPSHOT_KEPT", "during")
    System.put_env("JG_SNAPSHOT_ADDED", "during")
    :persistent_term.put(@owned, :during)
    :persistent_term.put(Juggernaut.Peer.SnapshotTest, :added)
    :persistent_term.put(@library, :during)

    restored = Snapshot.restore(snapshot)

    assert {:juggernaut, :jg_snapshot_changed} in restored.app_env
    assert {:juggernaut, :jg_snapshot_added} in restored.app_env
    assert Enum.sort(restored.os_env) == ["JG_SNAPSHOT_ADDED", "JG_SNAPSHOT_KEPT"]
    assert Enum.sort(restored.terms) == [Juggernaut.Peer.SnapshotTest, @owned]

    assert Application.get_env(:juggernaut, :jg_snapshot_changed) == :before
    assert Application.fetch_env(:juggernaut, :jg_snapshot_added) == :error
    assert System.get_env("JG_SNAPSHOT_KEPT") == "before"
    assert System.get_env("JG_SNAPSHOT_ADDED") == nil
    assert :persistent_term.get(@owned) == :before
    assert :persistent_term.get(Juggernaut.Peer.SnapshotTest, :none) == :none
    # A library's key is never touched.
    assert :persistent_term.get(@library) == :during
  after
    Application.delete_env(:juggernaut, :jg_snapshot_changed)
    Application.delete_env(:juggernaut, :jg_snapshot_added)
  end

  test "a deleted owned key and a deleted env var come back" do
    :persistent_term.put(@owned, :kept)
    System.put_env("JG_SNAPSHOT_KEPT", "kept")
    snapshot = Snapshot.take([Juggernaut.Peer.SnapshotTest])

    :persistent_term.erase(@owned)
    System.delete_env("JG_SNAPSHOT_KEPT")

    assert %{terms: [@owned], os_env: ["JG_SNAPSHOT_KEPT"]} = Snapshot.restore(snapshot)
    assert :persistent_term.get(@owned) == :kept
    assert System.get_env("JG_SNAPSHOT_KEPT") == "kept"
  end

  test "with Juggernaut as the project, the harness's keys survive a restore" do
    # Boot writes its state after taking the snapshot; when the owners are Juggernaut's
    # own modules, that key must not be erased as one a job added.
    boot_key = {Juggernaut.Peer.Boot, :jg_snapshot_state}
    switch_key = {Juggernaut.Peer.Switch, :jg_snapshot_state}
    project_key = {Juggernaut.Config, :jg_snapshot_cached}
    owners = [:juggernaut | Application.spec(:juggernaut, :modules)]

    snapshot = Snapshot.take(owners)
    assert Enum.all?(Snapshot.harness(), &(&1 in owners))
    refute Enum.any?(Snapshot.harness(), &MapSet.member?(snapshot.owners, &1))

    :persistent_term.put(boot_key, :state)
    :persistent_term.put(switch_key, :state)
    :persistent_term.put(project_key, :during)

    assert Snapshot.restore(snapshot).terms == [project_key]
    assert :persistent_term.get(boot_key) == :state
    assert :persistent_term.get(switch_key) == :state
    assert :persistent_term.get(project_key, :none) == :none
  after
    Enum.each(
      [
        {Juggernaut.Peer.Boot, :jg_snapshot_state},
        {Juggernaut.Peer.Switch, :jg_snapshot_state},
        {Juggernaut.Config, :jg_snapshot_cached}
      ],
      &:persistent_term.erase/1
    )
  end

  test "a module a job compiled in memory is deleted, and the boot set is kept" do
    snapshot = Snapshot.take([])
    assert MapSet.member?(snapshot.modules, __MODULE__)

    [{defined_module, _binary}] =
      Code.compile_string("defmodule JgSnapshotDefined, do: def(value, do: :defined)")

    assert defined_module.value() == :defined

    # `Code` also leaves the `:elixir_compiler_N` module of the compiled file loaded.
    {defined, compilers} =
      Enum.split_with(Snapshot.restore(snapshot).modules, &(&1 == JgSnapshotDefined))

    assert defined == [JgSnapshotDefined]
    assert compilers != []
    assert Enum.all?(compilers, &String.starts_with?(Atom.to_string(&1), "elixir_compiler_"))
    refute Enum.any?([JgSnapshotDefined | compilers], &:code.is_loaded/1)
    assert :code.is_loaded(__MODULE__)
    # Nothing is left to delete, and the module can be defined again without a clash.
    assert Snapshot.restore(snapshot).modules == []

    assert [{JgSnapshotDefined, _binary}] =
             Code.compile_string("defmodule JgSnapshotDefined, do: nil")
  after
    :code.purge(JgSnapshotDefined)
    :code.delete(JgSnapshotDefined)
    :code.purge(JgSnapshotDefined)
  end

  @tag :tmp
  test "a file a job required is forgotten, so the next job's require compiles it again",
       %{tmp_dir: dir} do
    file = Path.join(dir, "jg_snapshot_required.exs")
    File.write!(file, "defmodule JgSnapshotRequired, do: def(value, do: :required)")
    snapshot = Snapshot.take([])

    assert [{JgSnapshotRequired, _binary}] = Code.require_file(file)
    restored = Snapshot.restore(snapshot)
    assert restored.required == [file]
    assert JgSnapshotRequired in restored.modules
    refute file in Code.required_files()

    # Without the unrequire, this would return nil and leave the module undefined.
    assert [{module, _binary}] = Code.require_file(file)
    assert module.value() == :required
    assert Snapshot.restore(snapshot).required == [file]
  after
    :code.purge(JgSnapshotRequired)
    :code.delete(JgSnapshotRequired)
    :code.purge(JgSnapshotRequired)
  end

  # A process of the :jg_snapshot_app application (its group leader is the app's master)
  # running `initial_call` (as `:proc_lib` records it) that owns a public and a protected
  # table, each holding {:seed, 1}, and writes into the protected one on request.
  defp app_owner!(initial_call \\ {Map, :new, 0}) do
    test = self()

    pid =
      spawn_link(fn ->
        Process.group_leader(self(), :application_controller.get_master(:jg_snapshot_app))
        Process.put(:"$initial_call", initial_call)
        :ets.new(:jg_snapshot_public, [:named_table, :public, :set])
        :ets.new(:jg_snapshot_protected, [:named_table, :protected, :set])
        :ets.insert(:jg_snapshot_public, {:seed, 1})
        :ets.insert(:jg_snapshot_protected, {:seed, 1})
        send(test, :tables_ready)
        owner_loop()
      end)

    assert_receive :tables_ready
    pid
  end

  defp owner_loop do
    receive do
      {:insert, from, object} ->
        :ets.insert(:jg_snapshot_protected, object)
        send(from, :inserted)
        owner_loop()
    end
  end

  # An application with no processes of its own, started for its master alone.
  defp start_app!(opts \\ []) do
    app = Juggernaut.SnapshotApp.start!(opts)
    on_exit(&Juggernaut.SnapshotApp.stop/0)
    app
  end

  test "an app's public table is put back as it was at boot; a protected one is residue" do
    start_app!()
    owner = app_owner!()
    # A table of no application of the project is not recorded.
    :ets.new(:jg_snapshot_foreign, [:named_table, :public])
    snapshot = Snapshot.take([Map], [:jg_snapshot_app])

    assert snapshot.tables |> Map.keys() |> Enum.sort() ==
             [:jg_snapshot_protected, :jg_snapshot_public]

    assert Snapshot.residue(snapshot) == []

    # A memo a job filled, and a wrong value written over a boot object.
    :ets.insert(:jg_snapshot_public, [{:memo, 5}, {:seed, 99}])
    send(owner, {:insert, self(), {:memo, 7}})
    assert_receive :inserted
    :ets.insert(:jg_snapshot_foreign, {:left, 1})

    assert Snapshot.residue(snapshot) == [
             "ETS table :jg_snapshot_protected (protected) differs from boot",
             "ETS table :jg_snapshot_public (public) differs from boot"
           ]

    assert Snapshot.restore(snapshot).tables == [:jg_snapshot_public]
    assert :ets.tab2list(:jg_snapshot_public) == [{:seed, 1}]
    assert Enum.sort(:ets.tab2list(:jg_snapshot_protected)) == [{:memo, 7}, {:seed, 1}]
    assert :ets.tab2list(:jg_snapshot_foreign) == [{:left, 1}]

    assert Snapshot.residue(snapshot) == [
             "ETS table :jg_snapshot_protected (protected) differs from boot"
           ]

    # Nothing differs any more in the public table, so nothing is written again.
    assert Snapshot.restore(snapshot).tables == []
  end

  test "a table a library process owns in the app's tree is neither put back nor residue" do
    start_app!()
    # Ecto's pool queue is such a table: DBConnection.ConnectionPool runs under the app's
    # repo, and the queue's contents change with every checkout.
    _owner = app_owner!({DBConnection.ConnectionPool, :init, 1})
    snapshot = Snapshot.take([Map], [:jg_snapshot_app])
    assert snapshot.tables == %{}

    :ets.insert(:jg_snapshot_public, {:checkout, 1})
    assert Snapshot.residue(snapshot) == []
    assert Snapshot.restore(snapshot).tables == []
    assert {:checkout, 1} in :ets.tab2list(:jg_snapshot_public)
  end

  test "a table the app's start process creates in start/2 is recorded and put back" do
    start_app!(table: true)
    owner = :ets.info(:jg_snapshot_start_table, :owner)
    # The real start process has no `$initial_call`, so proc_lib cannot name it.
    refute match?({:application_master, _, _}, :proc_lib.translate_initial_call(owner))

    snapshot = Snapshot.take([Map], [:jg_snapshot_app])
    assert Map.keys(snapshot.tables) == [:jg_snapshot_start_table]

    # A wrong value a mutant wrote is residue, then put back for the next job.
    :ets.insert(:jg_snapshot_start_table, [{:memo, :wrong}, {:seed, 2}])

    assert Snapshot.residue(snapshot) == [
             "ETS table :jg_snapshot_start_table (public) differs from boot"
           ]

    assert Snapshot.restore(snapshot).tables == [:jg_snapshot_start_table]
    assert :ets.tab2list(:jg_snapshot_start_table) == [{:seed, 1}]
    assert Snapshot.residue(snapshot) == []
  end

  test "a process that only claims the start process's initial call is not the project's" do
    start_app!()
    _owner = app_owner!({:application_master, :start_it, 4})
    assert Snapshot.take([Map], [:jg_snapshot_app]).tables == %{}
  end

  test "a project server whose state changed since boot is residue, never put back" do
    start_app!()
    sup = Juggernaut.SnapshotApp.supervisor()
    # An agent started from {Map, :new, []} carries that initial call, as a GenServer
    # carries {Module, :init, 1}: Map stands for a project module here.
    spec = %{id: :memo, start: {Agent, :start_link, [Map, :new, []]}}
    {:ok, memo} = Supervisor.start_child(sup, spec)

    # Only servers of the owners' modules are watched.
    assert Snapshot.take([], [:jg_snapshot_app]).servers == %{}
    snapshot = Snapshot.take([Map], [:jg_snapshot_app])
    assert snapshot.servers == %{memo => {Map, %{}}}
    assert Snapshot.residue(snapshot) == []

    Agent.update(memo, &Map.put(&1, 2, 5))
    assert Snapshot.residue(snapshot) == ["the state of Map differs from boot"]
    Snapshot.restore(snapshot)
    assert Agent.get(memo, & &1) == %{2 => 5}

    # A server gone since boot is the health check's to report.
    :ok = Supervisor.terminate_child(sup, :memo)
    assert Snapshot.residue(snapshot) == []
  end

  test "a server of a lasting module is not recorded, so its state is never residue" do
    start_app!()
    sup = Juggernaut.SnapshotApp.supervisor()
    ring = %{id: :ring, start: {Agent, :start_link, [Map, :new, []]}}
    memo = %{id: :memo, start: {Agent, :start_link, [MapSet, :new, []]}}
    {:ok, ring} = Supervisor.start_child(sup, ring)
    {:ok, memo} = Supervisor.start_child(sup, memo)

    snapshot = Snapshot.take([Map, MapSet], [:jg_snapshot_app], [Map])
    assert snapshot.servers == %{memo => {MapSet, MapSet.new()}}

    Agent.update(ring, &Map.put(&1, :event, 1))
    assert Snapshot.residue(snapshot) == []

    # A server of a module not listed is still watched.
    Agent.update(memo, &MapSet.put(&1, :kept))
    assert Snapshot.residue(snapshot) == ["the state of MapSet differs from boot"]
  end

  test "server_state/1 reads a server's state, and tells a silent server from a dead one" do
    {:ok, agent} = Agent.start_link(fn -> %{memo: 1} end)
    assert Snapshot.server_state(agent) == {:ok, %{memo: 1}}

    silent = spawn_link(fn -> receive(do: (:stop -> :ok)) end)
    assert Snapshot.server_state(silent) == :timeout

    ref = Process.monitor(silent)
    send(silent, :stop)
    assert_receive {:DOWN, ^ref, :process, ^silent, :normal}
    assert Snapshot.server_state(silent) == :gone
  end
end
