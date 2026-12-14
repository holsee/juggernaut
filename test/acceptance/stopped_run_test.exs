defmodule Juggernaut.Acceptance.StoppedRunTest do
  @moduledoc """
  A real `mix juggernaut` on `plain_lib`, stopped by SIGTERM while its mutants run, as
  `docker stop` or a cancelled job does: it exits 143 and never 0 (a pass), says so
  on stderr, releases the checkout lock, records no run, leaves no process and an
  empty `--output` file, so an earlier run's pass there is not read as this one's. One
  that SIGKILL ends says nothing itself, so the tasks that read the latest run do.
  """
  use Juggernaut.IntegrationCase, async: false

  @moduletag :e2e
  @moduletag timeout: 600_000

  alias Juggernaut.ChildVm
  alias Juggernaut.CLI
  alias Juggernaut.FixtureProject
  alias Juggernaut.Store
  alias Juggernaut.Store.History
  alias Juggernaut.Store.Layout
  alias Juggernaut.Store.Runs
  alias Mix.Tasks.Juggernaut, as: Tasks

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

    argv = ~w(juggernaut --files lib/plain_lib/core.ex --workers 2 --no-server --no-cache --stream --output run.json)
    vm = "mix" |> ChildVm.start(argv, cd: root, env: env()) |> ChildVm.until(~s("status":"killed"))

    processes = ChildVm.descendants(vm)
    assert length(processes) >= 2
    assert File.exists?(Layout.lock_file(store))

    assert {143, output} = ChildVm.stop(vm, "TERM")
    assert output =~ "error: mix juggernaut was stopped by SIGTERM (exit 143, "
    refute output =~ ~s("event":"run_finished")

    refute File.exists?(Layout.lock_file(store))
    assert File.read!(output_file) == ""
    assert History.read(store).records == []
    assert gone?(processes, 50), "still running: #{inspect(Enum.filter(processes, &alive?/1))}"
  end

  test "after a run that SIGKILL ended, the tasks that read the latest run say so" do
    root = FixtureProject.copy!("plain_lib", "acceptance_killed_run")
    store = Store.root(root)
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(Mix.Shell.IO) end)

    ctx = %{
      env: %{},
      root: root,
      deps_path: Mix.Project.deps_path(),
      progress: fn _line -> :ok end
    }

    files = ~w(--files lib/plain_lib/core.ex --workers 2 --no-server --no-cache)
    {code, _out, _err} = task(Tasks, files ++ ~w(--format agent), ctx)
    assert code in [0, 1]
    {:ok, shown} = Runs.load(store, {:latest, 0})
    [mutant | _] = shown.mutants
    File.write!(Path.join(root, "test/plain_lib/slow_test.exs"), @slow_test)

    vm =
      "mix"
      |> ChildVm.start(["juggernaut", "--stream" | files], cd: root, env: env())
      |> ChildVm.until(~s("status":"killed"))

    [_, killed] = Regex.run(~r/"event":"run_started","run_id":"([^"]+)"/, vm.seen)
    assert {137, _output} = ChildVm.stop(vm, "KILL")
    assert Runs.list(store) == [shown.id]

    for {module, argv} <- [
          {Tasks.Survivors, []},
          {Tasks.Explain, [mutant.id]},
          {Tasks.Report, []},
          {Tasks.Check, [mutant.id]},
          {Tasks.Triage, [mutant.id, "--equivalent", "--reason", "the same"]}
        ] do
      {_code, _out, err} = task(module, argv, ctx)

      assert Enum.any?(err, &(&1 =~ "warning: the latest run, #{killed} " and &1 =~ shown.id)),
             "#{inspect(module)} said #{inspect(err)}"
    end

    for {module, argv, path} <- [
          {Tasks.Survivors, ~w(--format agent), []},
          {Tasks.Explain, [mutant.id | ~w(--format agent)], []},
          {Tasks.Check, [mutant.id | ~w(--format agent)], []},
          {Tasks.Check, [mutant.id | ~w(--format json)], ["juggernaut"]}
        ] do
      {_code, [json], _err} = task(module, argv, ctx)
      found = json |> Jason.decode!() |> get_in(path ++ ["unfinished_run"])
      assert %{"run_id" => ^killed, "state" => "stopped"} = found
    end

    assert File.read!(Layout.report_file(store)) =~ "The latest run, #{killed} "
  end

  defp env do
    [
      {~c"MIX_ENV", ~c"test"},
      {~c"MIX_DEPS_PATH", String.to_charlist(Mix.Project.deps_path())}
    ]
  end

  defp task(module, argv, ctx) do
    code = CLI.run(module, argv, ctx)
    {code, said(:info), said(:error)}
  end

  defp said(kind) do
    receive do
      {:mix_shell, ^kind, [text]} -> [text | said(kind)]
    after
      0 -> []
    end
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
