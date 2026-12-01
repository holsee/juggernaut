defmodule PlainLib.PoolModeTest do
  use ExUnit.Case

  # No per-test timeout, so a hang runs into the job's deadline, which names the test.
  @tag timeout: :infinity
  test "follows the pool mode" do
    case System.get_env("JG_POOL_MODE", "") do
      "halt" -> System.halt(3)
      "hang" -> Process.sleep(:infinity)
      "fail" -> flunk("failing on purpose")
      "flaky" -> flaky(System.fetch_env!("JG_FLAKY_FILE"))
      _pristine -> :ok
    end

    assert true
  end

  # Fails the first time it runs in a worker, passes after.
  defp flaky(file) do
    if File.exists?(file) do
      :ok
    else
      File.write!(file, "ran\n")
      flunk("flaky on purpose")
    end
  end
end
