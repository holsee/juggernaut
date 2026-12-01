defmodule Juggernaut.Pool.VmTest do
  @moduledoc """
  The real VM of a worker, on bare `:peer` nodes with no project loaded: what the
  worker's tests take from `Juggernaut.FakeVm` holds of it.
  """
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Pool.Vm

  @opts %{connection: :standard_io, peer_down: :crash, wait_boot: 60_000}

  test "starts a VM linked to the caller, calls into it and stops it" do
    assert {:ok, vm} = Vm.start(nil, @opts)
    assert {:links, links} = Process.info(self(), :links)
    assert vm in links

    assert Vm.call(vm, :erlang, :+, [1, 2], 5_000) == 3
    assert Vm.call(vm, :os, :getenv, [~c"JG_VM_TEST"], 5_000) == false

    ref = Process.monitor(vm)
    assert Vm.stop(vm) == :ok
    assert_receive {:DOWN, ^ref, :process, ^vm, _reason}
    assert Vm.stop(vm) == :ok
  end

  test "a call raises what raised in the VM, and exits past its deadline" do
    assert {:ok, vm} = Vm.start(nil, Map.put(@opts, :env, [{~c"JG_VM_TEST", ~c"set"}]))
    assert Vm.call(vm, :os, :getenv, [~c"JG_VM_TEST"], 5_000) == ~c"set"

    assert_raise ArgumentError, fn -> Vm.call(vm, :erlang, :binary_to_integer, ["x"], 5_000) end
    assert {:timeout, _call} = catch_exit(Vm.call(vm, :timer, :sleep, [:infinity], 50))
    assert Vm.stop(vm) == :ok
  end

  test "a VM that cannot start is {:start, reason}" do
    # :peer's own process exits as its start fails, which a linked caller hears.
    Process.flag(:trap_exit, true)
    opts = Map.put(@opts, :exec, ~c"/nowhere/erl")
    assert {:error, {:start, _reason}} = Vm.start(nil, opts)
  end
end
