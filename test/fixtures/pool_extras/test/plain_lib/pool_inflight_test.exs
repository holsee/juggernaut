# Two async modules for `Pool.FixtureTest`: in a worker whose JG_POOL_MODE is "fail", the
# first test fails once the second is running, so `max_failures: 1` stops the run while the
# second is still in flight. ExUnit reports that test started, never finished.
defmodule PlainLib.PoolInflightSlowTest do
  use ExUnit.Case, async: true

  test "is still running when the run stops" do
    Process.register(self(), :plain_lib_inflight_slow)
    Process.sleep(500)
    assert true
  end
end

defmodule PlainLib.PoolInflightFailTest do
  use ExUnit.Case, async: true

  test "fails while the slow test runs" do
    if System.get_env("JG_POOL_MODE") == "fail" do
      await_slow(100)
      flunk("failing on purpose while the slow test runs")
    end

    assert true
  end

  defp await_slow(0), do: flunk("the slow test never started")

  defp await_slow(tries) do
    if Process.whereis(:plain_lib_inflight_slow) == nil do
      Process.sleep(10)
      await_slow(tries - 1)
    end
  end
end
