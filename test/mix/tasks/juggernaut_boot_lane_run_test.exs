defmodule Mix.Tasks.JuggernautBootLaneRunTest do
  @moduledoc """
  `mix juggernaut` on a copy of `test/fixtures/genserver_app`, scoped to the singleton
  that builds its greeting while the app starts: its mutants run in the boot lane, each
  on a fresh worker with the mutant on before the app starts.
  """
  # Mix.shell/1 is global, so these tests run serially.
  use ExUnit.Case, async: false

  alias Juggernaut.CLI
  alias Juggernaut.PoolHelpers
  alias Juggernaut.Store
  alias Juggernaut.Store.Runs

  @moduletag :fixture
  @moduletag timeout: 900_000
  @moduletag capture_log: true

  setup_all do
    repo = Path.expand("../../..", __DIR__)
    fixture = Path.join(repo, "test/fixtures/genserver_app")
    root = Path.join(Mix.Project.build_path(), "fixture_run_genserver_app")
    File.rm_rf!(root)
    File.mkdir_p!(root)

    for name <- ~w(lib test mix.exs),
        do: File.cp_r!(Path.join(fixture, name), Path.join(root, name))

    mix = root |> Path.join("mix.exs") |> File.read!()
    File.write!(Path.join(root, "mix.exs"), String.replace(mix, ~s("../../.."), inspect(repo)))
    File.cp!(Path.join(repo, "mix.lock"), Path.join(root, "mix.lock"))

    cover = PoolHelpers.cover_root!("run_genserver_app")
    Mix.shell(Mix.Shell.Process)

    on_exit(fn ->
      Mix.shell(Mix.Shell.IO)
      PoolHelpers.import_cover(cover)
    end)

    ctx = %{
      env: %{},
      root: root,
      deps_path: Mix.Project.deps_path(),
      worker_opts: PoolHelpers.cover_opts(cover),
      progress: fn _line -> :ok end
    }

    argv = ~w(--files lib/genserver_app/greeter.ex --workers 2 --format agent --seed 3)
    code = CLI.run(Mix.Tasks.Juggernaut, argv, ctx)
    {:ok, run} = Runs.load(Store.root(root), {:latest, 0})
    %{code: code, run: run}
  end

  defp result(run, function, original) do
    mutant =
      Enum.find(run.mutants, &(&1.function == function and &1.original == original))

    run.results[mutant.id]
  end

  test "a mutant that stops the app from starting is a boot kill", %{run: run} do
    assert %{status: :killed, kill_kind: :boot, selection: :boot, worker: :boot} =
             result(run, {:init, 1}, "{:ok, nil}")

    # The lane's control (its suite once with every mutant off) passed.
    assert result(run, {:init, 1}, "{:ok, nil}").control == :passed
  end

  test "a boot mutant the app survives runs the suite, which kills it", %{run: run} do
    assert %{status: :killed, kill_kind: :assertion, selection: :boot, control: :passed} =
             result(run, {:build, 1}, ~s("hello, "))
  end

  test "the boot lane is a phase of its own and nothing is a harness error", %{run: run} do
    assert :boot_lane in Enum.map(run.phases, & &1.name)
    assert run.summary.counts.harness_error == 0 and run.summary.counts.pending == 0
    assert Enum.count(run.results, fn {_id, r} -> r.selection == :boot end) > 2
  end

  test "the exit code follows the verdict", %{code: code, run: run} do
    assert code == run.summary.exit_code and code in [0, 1]
  end
end
