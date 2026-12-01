defmodule Juggernaut.Engine.HarnessTest do
  @moduledoc """
  The real harness's own code: stopping a pool. Its other callbacks delegate, and the
  fixture tests run them end to end.
  """
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Engine.Harness

  test "stop_pool/1 unlinks the pool and shuts it down, leaving the caller running" do
    {:ok, pool} = Supervisor.start_link([], strategy: :one_for_one)
    ref = Process.monitor(pool)

    assert Harness.stop_pool(pool) == :ok

    assert_receive {:DOWN, ^ref, :process, ^pool, :shutdown}
    refute Process.alive?(pool)
    assert {:links, links} = Process.info(self(), :links)
    refute pool in links
  end

  test "is a complete harness: every callback is implemented" do
    callbacks = Harness.behaviour_info(:callbacks)
    assert length(callbacks) == 13
    for {name, arity} <- callbacks, do: assert(function_exported?(Harness, name, arity))
  end
end
