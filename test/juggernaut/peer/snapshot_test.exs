defmodule Juggernaut.Peer.SnapshotTest do
  # Snapshot.restore/1 puts back the whole VM's application and OS environment, so this
  # module never runs alongside others.
  use ExUnit.Case, async: false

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

    assert Snapshot.restore(snapshot) == %{app_env: [], os_env: [], terms: []}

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
end
