defmodule Juggernaut.Acceptance.StoppedRunTest do
  @moduledoc """
  A real `mix juggernaut` on `plain_lib`, stopped by SIGTERM while its mutants run, as
  `docker stop` or a cancelled job does: it exits 143 and never 0 (a pass), says that it
  gave no verdict, releases the checkout lock, records no run, leaves no process and no
  `--output` file, so an earlier run's pass there is not read as this one's.
  """
  use Juggernaut.IntegrationCase, async: false

  @moduletag :e2e
  @moduletag timeout: 600_000

  alias Juggernaut.ChildVm
  alias Juggernaut.FixtureProject
  alias Juggernaut.Store
  alias Juggernaut.Store.History
  alias Juggernaut.Store.Layout

  # Slow enough that mutants are still running when the first kill is told.
  @slow_test """
  defmodule PlainLib.SlowTest do
    use ExUnit.Case

    test "clamps, slowly" do
      Process.sleep(300)
      assert PlainLib.Core.clamp(5, 1, 3) == 3
    end
  end
  """

  test "a run stopped while its mutants run exits 143 and leaves nothing behind" do
    root = FixtureProject.copy!("plain_lib", "acceptance_stopped_run")
    File.write!(Path.join(root, "test/plain_lib/slow_test.exs"), @slow_test)
    store = Store.root(root)
    output_file = Path.join(root, "run.json")
    File.write!(output_file, ~s({"summary": {"verdict": "pass"}}))

    env = [
      {~c"MIX_ENV", ~c"test"},
      {~c"MIX_DEPS_PATH", String.to_charlist(Mix.Project.deps_path())}
    ]

    argv = ~w(juggernaut --files lib/plain_lib/core.ex --workers 2 --no-server --no-cache --stream --output run.json)
    vm = "mix" |> ChildVm.start(argv, cd: root, env: env) |> ChildVm.until(~s("status":"killed"))

    processes = ChildVm.descendants(vm)
    assert length(processes) >= 2
    assert File.exists?(Layout.lock_file(store))

    assert {143, output} = ChildVm.stop(vm, "TERM")
    assert output =~ "error: mix juggernaut was stopped by SIGTERM and gave no verdict (exit 143)"
    refute output =~ ~s("event":"run_finished")

    refute File.exists?(Layout.lock_file(store))
    refute File.exists?(output_file)
    assert History.read(store).records == []
    assert gone?(processes, 50), "still running: #{inspect(Enum.filter(processes, &alive?/1))}"
  end

  # Within 5 seconds: a worker ends when its input closes, just after the VM has gone.
  defp gone?(processes, tries) do
    cond do
      not Enum.any?(processes, &alive?/1) -> true
      tries == 0 -> false
      true -> Process.sleep(100) && gone?(processes, tries - 1)
    end
  end

  # A process that has ended but was not reaped (no init in the container) has no cmdline.
  defp alive?(os_pid), do: File.read("/proc/#{os_pid}/cmdline") not in [{:error, :enoent}, {:ok, ""}]
end
