defmodule Mix.Tasks.JuggernautBootLaneRunTest do
  @moduledoc """
  `mix juggernaut` on a copy of `test/fixtures/genserver_app`, scoped to the singleton
  that builds its greeting while the app starts (no test runs that code again) and to
  `Limits`, which the app computes at boot and its tests call again. Both are in the boot
  set: the limits' mutants are tried first on a warm worker, where their tests kill them;
  the greeter's go to the boot lane, two fresh workers at once, each with the mutant on
  before the app starts.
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

    argv =
      ~w(--files lib/genserver_app/greeter.ex --files lib/genserver_app/limits.ex) ++
        ~w(--workers 2 --format agent --seed 3)

    code = CLI.run(Mix.Tasks.Juggernaut, argv, ctx)
    {:ok, run} = Runs.load(Store.root(root), {:latest, 0})
    %{code: code, run: run}
  end

  defp result(run, function, original) do
    mutant =
      Enum.find(run.mutants, &(&1.function == function and &1.original == original))

    run.results[mutant.id]
  end

  defp results_of(run, module) do
    for mutant <- run.mutants, mutant.module == module, do: run.results[mutant.id]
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

  test "boot-set mutants that tests run again are settled on a warm worker", %{run: run} do
    limits = results_of(run, GenserverApp.Limits)
    warm = Enum.filter(limits, &(&1.selection == :warm_first))

    assert warm != []

    for result <- warm do
      assert %{status: :killed, control: :passed} = result
      assert is_integer(result.worker) and result.kill_kind in [:assertion, :exception]
    end

    # The greeter's code runs only at boot: none of its mutants is settled warm.
    refute Enum.any?(results_of(run, GenserverApp.Greeter), &(&1.selection == :warm_first))
  end

  test "the run records its boot set: settled warm against run in the boot lane", %{run: run} do
    lane = run.boot_lane
    warm = Enum.count(run.results, fn {_id, r} -> r.selection == :warm_first end)
    boot = Enum.count(run.results, fn {_id, r} -> r.selection == :boot end)

    assert lane.warm_settled == warm and lane.boot_lane == boot
    assert lane.boot_set == warm + boot and lane.warm_tried >= warm
    assert lane.concurrency == 2
    assert lane.reason =~ "2 at once"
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
