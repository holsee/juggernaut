defmodule Juggernaut.Runner.BootLaneTest do
  use ExUnit.Case, async: true

  alias Juggernaut.Config
  alias Juggernaut.Error
  alias Juggernaut.Pool.Worker
  alias Juggernaut.Runner.BootLane

  defp lost(reason), do: Worker.boot_error(:boot, {:call, reason}, "")

  defp config(connections \\ []) do
    connections = Keyword.merge([budget: :none, per_worker: :auto], connections)
    struct(Config, workers: :auto, worker_schedulers: 2, connections: connections)
  end

  describe "concurrency/2" do
    test "with no budget and the pool stopped, as many as the pool had" do
      assert {8, reason} = BootLane.concurrency(config(), %{jobs: 430, pool: 8, live: 0})

      assert reason ==
               "8 at once (430 mutants, a pool of 8): no connection budget is set, so as " <>
                 "many as the pool's workers, whose connections the pool's boot held at once"
    end

    test "never more than the jobs, never fewer than one" do
      assert {3, _} = BootLane.concurrency(config(), %{jobs: 3, pool: 8, live: 0})

      assert {1, "1 at once (1 mutant, a pool of 8): " <> _} =
               BootLane.concurrency(config(), %{jobs: 1, pool: 8, live: 0})
    end

    test "with no budget and live pool workers (the server), one at a time" do
      assert {1, reason} = BootLane.concurrency(config(), %{jobs: 40, pool: 8, live: 8})
      assert reason =~ "8 pool workers stay up and no connection budget is set, so one at a time"
      assert reason =~ "set connections: [budget: N]"
    end

    test "a budget gives what the live workers leave of it, counting every peer the same" do
      # per_worker :auto is twice worker_schedulers (2): 4 connections a peer.
      assert {5, reason} =
               BootLane.concurrency(config(budget: 20), %{jobs: 40, pool: 8, live: 0})

      assert reason =~ "a budget of 20 connections at 4 per worker"

      assert {2, reason} =
               BootLane.concurrency(config(budget: 40), %{jobs: 40, pool: 8, live: 8})

      assert reason =~ ", less 8 live pool workers"

      assert {1, reason} =
               BootLane.concurrency(config(budget: 32, per_worker: 4), %{
                 jobs: 9,
                 pool: 8,
                 live: 8
               })

      assert reason =~ "leaves no room, so one at a time"
      assert {8, _} = BootLane.concurrency(config(budget: 400), %{jobs: 40, pool: 8, live: 0})
    end
  end

  describe "boot_failure/2" do
    test "the app or the tests failing to load with the switch on is a boot kill" do
      for stage <- [:start, :tests], switched? <- [true, false] do
        error = Worker.boot_error(:boot, %{stage: stage, message: "no"}, "")
        assert BootLane.boot_failure(error, switched?) == {:killed, :boot, error.message}
      end
    end

    test "a peer that dies with the switch on is a crash kill" do
      error = lost({:exit, {:exit_status, 137}})
      assert BootLane.boot_failure(error, true) == {:killed, :crash, error.message}
    end

    test "a peer that hangs past the boot timeout with the switch on is a timeout kill" do
      error = lost({:exit, {:timeout, {:peer, :call, []}}})
      assert BootLane.boot_failure(error, true) == {:killed, :timeout, error.message}
    end

    test "a peer lost before the switch is on is an infrastructure error" do
      for reason <- [{:exit, :noconnection}, {:exit, {:timeout, {:peer, :call, []}}}] do
        error = lost(reason)
        assert BootLane.boot_failure(error, false) == {:error, error}
      end
    end

    test "a failure before the switch, or a peer that never started, is infrastructure" do
      for reason <- [%{stage: :project, message: "x"}, %{stage: :setup, message: "y"}] do
        error = Worker.boot_error(:boot, reason, "")
        assert {:error, %Error{type: :infrastructure}} = BootLane.boot_failure(error, true)
      end

      unstarted = Worker.boot_error(:boot, {:start, :enoent}, "")
      assert BootLane.boot_failure(unstarted, true) == {:error, unstarted}
    end
  end
end
