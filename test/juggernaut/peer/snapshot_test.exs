defmodule Juggernaut.Peer.SnapshotTest do
  # Snapshot.restore/1 puts back the whole VM's application and OS environment, so this
  # module never runs alongside others.
  use ExUnit.Case, async: false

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

    assert Snapshot.restore(snapshot) == %{app_env: [], os_env: [], terms: [], modules: []}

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
end
