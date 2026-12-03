defmodule Juggernaut.Peer.HealthTest do
  # The fingerprint counts the whole VM's processes, tables and names.
  use Juggernaut.UnitCase, async: false

  # Drives the worker-side harness (switch, recorder, snapshot) that a mutation worker
  # runs on: left out of Juggernaut's own mutation runs (test_helper.exs).
  @moduletag :harness

  alias Juggernaut.Peer.Health

  defp fingerprint(overrides \\ %{}) do
    Map.merge(
      %{
        registered: MapSet.new([:a]),
        named_tables: MapSet.new([:t]),
        tables: 10,
        logger: {:warning, [:default]},
        sandbox_owners: 0,
        processes: 100,
        ports: 5,
        memory_modules: MapSet.new([Demo.Test]),
        supervisors: %{[:app, :child] => :c.pid(0, 1, 0)}
      },
      overrides
    )
  end

  describe "drift/2" do
    test "the same fingerprint has no drift; falling counts are not drift" do
      assert Health.drift(fingerprint(), fingerprint()) == []
      assert Health.drift(fingerprint(), fingerprint(%{processes: 90, ports: 3, tables: 9})) == []
    end

    test "each kind of drift is reported" do
      now =
        fingerprint(%{
          registered: MapSet.new([:b]),
          named_tables: MapSet.new([:t, :u]),
          tables: 11,
          logger: {:debug, [:default]},
          sandbox_owners: 1,
          processes: 101,
          ports: 6,
          memory_modules: MapSet.new([Demo.Test, Demo.Leaked]),
          supervisors: %{[:app, :child] => :c.pid(0, 2, 0)}
        })

      assert Health.drift(fingerprint(), now) == [
               "registered names drifted: added [:b], removed [:a]",
               "named ETS tables drifted: added [:u], removed []",
               "ETS tables grew: 10 after boot, 11 now",
               "Logger level and handlers drifted: {:warning, [:default]} to {:debug, [:default]}",
               "Ecto sandbox owners grew: 0 after boot, 1 now",
               "processes grew: 100 after boot, 101 now",
               "ports grew: 5 after boot, 6 now",
               "modules loaded from memory drifted: added [Demo.Leaked], removed []",
               "supervision tree drifted at [[:app, :child]]"
             ]
    end

    test "a supervisor child that appears or goes away is drift" do
      now = fingerprint(%{supervisors: %{[:app, :other] => {:children, 2}}})

      assert ["supervision tree drifted at [[:app, :child], [:app, :other]]"] =
               Health.drift(fingerprint(), now)
    end
  end

  describe "fingerprint/1 and check/3 on this VM" do
    test "a leaked named process is drift until it goes" do
      boot = Health.fingerprint([])
      assert Health.check(boot, [], attempts: 1) == []

      pid = spawn(fn -> receive do: (:stop -> :ok) end)
      Process.register(pid, :jg_health_leak)
      ref = Process.monitor(pid)

      reasons = Health.check(boot, [], attempts: 2, pause_ms: 1)
      assert Enum.any?(reasons, &(&1 =~ "registered names drifted: added [:jg_health_leak]"))

      send(pid, :stop)
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
      assert Health.check(boot, [], attempts: 5, pause_ms: 5) == []
    end

    test "a process count that grew names the new processes and how they started" do
      boot = Health.fingerprint([])
      pid = :proc_lib.spawn(fn -> receive do: (:stop -> :ok) end)
      ref = Process.monitor(pid)

      reasons = Health.check(boot, [], attempts: 1)
      assert Enum.any?(reasons, &(&1 =~ "processes grew"))
      assert [named] = Enum.filter(reasons, &String.starts_with?(&1, "new processes ("))
      assert named =~ inspect(pid) <> " started as {Juggernaut.Peer.HealthTest"
      assert named =~ "ancestors [#{inspect(self())}"

      send(pid, :stop)
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
    end

    test "the process running the check is never listed as new" do
      parent = self()
      # Boot is taken in one process and checked from another, as a worker's calls are.
      boot = Task.await(Task.async(fn -> Health.fingerprint([]) end))

      reasons =
        Task.await(
          Task.async(fn ->
            send(parent, {:checker, self()})
            Health.check(boot, [], attempts: 1)
          end)
        )

      assert_receive {:checker, checker}
      refute Enum.any?(reasons, &(&1 =~ inspect(checker)))
    end

    test "state a lasting supervisor's subtree gains is not drift; anything else still is" do
      lasting =
        start_supervised!({DynamicSupervisor, strategy: :one_for_one, name: :jg_health_lasting})

      boot = Health.fingerprint([], [:jg_health_lasting])
      plain = Health.fingerprint([])

      # A pool started on first use: a named child, its own ETS table, a helper it spawns.
      {:ok, pool} =
        DynamicSupervisor.start_child(lasting, %{
          id: :pool,
          start:
            {Agent, :start_link,
             [
               fn ->
                 :ets.new(:jg_health_pool_table, [:named_table, :public])
                 spawn_link(fn -> Process.sleep(:infinity) end)
                 :pool
               end,
               [name: :jg_health_pool]
             ]}
        })

      assert is_pid(pool)
      assert Health.check(boot, [], attempts: 1, lasting: [:jg_health_lasting]) == []

      # Without the setting the same state is drift, and the check names where it lives.
      reasons = Health.check(plain, [], attempts: 1)
      assert Enum.any?(reasons, &(&1 =~ "registered names drifted: added [:jg_health_pool]"))

      assert Enum.any?(
               reasons,
               &(&1 =~ "named ETS tables drifted: added [:jg_health_pool_table]")
             )

      assert List.last(reasons) ==
               "the new state is under [:jg_health_lasting]: if tests are meant to leave it " <>
                 "there, list them in :lasting_supervisors (.juggernaut.exs)"

      # A leak outside the lasting subtree is drift with the setting too.
      leak = spawn(fn -> receive do: (:stop -> :ok) end)
      Process.register(leak, :jg_health_other_leak)
      ref = Process.monitor(leak)

      assert [reason | _] = Health.check(boot, [], attempts: 1, lasting: [:jg_health_lasting])
      assert reason =~ "added [:jg_health_other_leak]"
      send(leak, :stop)
      assert_receive {:DOWN, ^ref, :process, ^leak, :normal}
    end

    test "a lasting supervisor in an app's tree is watched for a restart, not its children" do
      kept_spec = %{
        id: :kept,
        type: :supervisor,
        start: {DynamicSupervisor, :start_link, [[name: :jg_health_tree]]}
      }

      outer =
        start_supervised!(%{
          id: :outer,
          type: :supervisor,
          start: {Supervisor, :start_link, [[kept_spec], [strategy: :one_for_one]]}
        })

      kept = Process.whereis(:jg_health_tree)
      {:ok, _child} = DynamicSupervisor.start_child(kept, {Agent, fn -> :ok end})

      assert Health.tree(outer, [:app], MapSet.new([kept])) == [{[:app, :kept], kept}]

      assert Health.tree(outer, [:app]) ==
               [{[:app, :kept], kept}, {[:app, :kept], {:children, 1}}]
    end

    test "lasting_residue/2 names a lasting supervisor whose subtree changed since boot" do
      lasting =
        start_supervised!({DynamicSupervisor, strategy: :one_for_one, name: :jg_health_kept})

      boot = Health.lasting_counts([:jg_health_kept, :jg_health_not_running])
      assert boot == %{jg_health_kept: 1}
      assert Health.lasting_residue(boot, [:jg_health_kept]) == []

      {:ok, _child} = DynamicSupervisor.start_child(lasting, {Agent, fn -> :ok end})

      assert Health.lasting_residue(boot, [:jg_health_kept]) == [
               "processes under lasting supervisor :jg_health_kept: 1 at boot, 2 now (a " <>
                 "survivor is rechecked on a fresh worker by design, as such state can spare a " <>
                 "mutant: one reboot per survivor; see lasting_supervisors)"
             ]
    end

    test "the supervision tree of an application lists children by path" do
      boot = Health.fingerprint([:logger])
      assert is_map(boot.supervisors)
      assert Enum.all?(Map.keys(boot.supervisors), &match?([:logger | _], &1))
    end

    test "tree/2 records children with ids by pid and counts children without" do
      sup = start_supervised!({DynamicSupervisor, strategy: :one_for_one})
      assert Health.tree(sup, [:dyn]) == []

      {:ok, _child} = DynamicSupervisor.start_child(sup, {Agent, fn -> :ok end})
      assert Health.tree(sup, [:dyn]) == [{[:dyn], {:children, 1}}]

      named =
        start_supervised!(%{
          id: :outer,
          type: :supervisor,
          start: {Supervisor, :start_link, [[{Agent, fn -> :ok end}], [strategy: :one_for_one]]}
        })

      assert [{[:outer, Agent], agent}] = Health.tree(named, [:outer])
      assert is_pid(agent)
    end
  end
end
