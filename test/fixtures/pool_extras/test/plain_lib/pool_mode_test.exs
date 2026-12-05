defmodule PlainLib.PoolModeTest do
  use ExUnit.Case

  # Names a project module while it compiles, without running it, as `doctest Mod` does:
  # the worker traces it as a compile-time input of this file (HOL-183).
  {:module, PlainLib.Core} = Code.ensure_loaded(PlainLib.Core)

  # No per-test timeout, so a hang runs into the job's deadline, which names the test.
  @tag timeout: :infinity
  test "follows the pool mode" do
    case System.get_env("JG_POOL_MODE", "") do
      "halt" -> System.halt(3)
      "hang" -> Process.sleep(:infinity)
      "fail" -> fail_noisily()
      "flaky" -> flaky(System.fetch_env!("JG_FLAKY_FILE"))
      _pristine -> :ok
    end

    assert true
  end

  # Writes what a failing command would, then fails: the output goes with the failure.
  defp fail_noisily do
    IO.puts("fatal: not a git repository (or any of the parent directories): .git")
    flunk("failing on purpose")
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
