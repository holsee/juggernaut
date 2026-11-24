defmodule Juggernaut.Peer.HealthTest do
  # The fingerprint counts the whole VM's processes, tables and names.
  use ExUnit.Case, async: false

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
