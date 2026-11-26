# A supervisor that runs from the boot on, as a library's pool supervisor does
# (Req's `Req.FinchSupervisor`): the test starts a named pool under it on first use, and
# the pool lasts, as such a pool does in a plain `mix test` run.
if Process.whereis(:jg_lasting_pools) == nil do
  {:ok, supervisor} = DynamicSupervisor.start_link(strategy: :one_for_one, name: :jg_lasting_pools)
  Process.unlink(supervisor)
end

defmodule PlainLib.PoolLastingTest do
  use ExUnit.Case

  test "starts a pool on first use" do
    pool = %{
      id: :pool,
      start:
        {Agent, :start_link,
         [
           fn ->
             :ets.new(:jg_lasting_pool, [:named_table, :public])
             :pool
           end,
           [name: :jg_lasting_pool]
         ]}
    }

    case DynamicSupervisor.start_child(:jg_lasting_pools, pool) do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end

    assert Agent.get(:jg_lasting_pool, & &1) == :pool
  end
end
