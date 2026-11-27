defmodule Mix.Tasks.JuggernautBootLaneRunTest do
  @moduledoc """
  `mix juggernaut` on a copy of `test/fixtures/genserver_app`, scoped to the singleton
  that builds its greeting while the app starts (no test runs that code again) and to
  `Limits`, which the app computes at boot and its tests call again. Both are in the boot
  set, decided in the boot lane, two fresh workers at once, each with the mutant on before
  the app starts. The limits' mutants are tried first on a warm worker, and the tests that
  kill one there run first in its boot-lane job; `Limits.window/1`'s warm kills are not
  confirmed there, so its mutants survive.
  """
  # Mix.shell/1 is global, so these tests run serially.
  use Juggernaut.IntegrationCase, async: false

  @moduletag :e2e

  alias Juggernaut.Acceptance
  alias Juggernaut.CLI
  alias Juggernaut.FixtureProject
  alias Juggernaut.PoolHelpers
  alias Juggernaut.Store
  alias Juggernaut.Store.Runs

  @moduletag timeout: 900_000
  @moduletag capture_log: true

  setup_all do
    root = FixtureProject.copy!("genserver_app", "run_genserver_app")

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

  # Pinned from a recorded run (ids are stable: DESIGN.md §6), as
  # `Juggernaut.Acceptance.GenserverAppTest` pinned them when it ran the greeter too.
  @greeter_known %{
    "Greeter.init/1:return_value:0148345" => {:killed, :boot},
    "Greeter.init/1:string:7866276" => {:killed, :assertion},
    "Greeter.init/1:atom:c1c7476" => {:survived, nil},
    "Greeter.build/1:guard_drop:8c15d6f" => {:survived, nil},
    "Greeter.build/1:string:8afb3ca" => {:killed, :assertion}
  }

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

    # The job records its boot's stage clocks, so a profile can say where its time went.
    assert [boot | _] = result(run, {:build, 1}, ~s("hello, ")).boots
    assert Enum.all?([:setup, :start, :tests, :ready], &is_integer(boot[&1]))

    # A boot that failed (the app did not start) records none.
    assert result(run, {:init, 1}, "{:ok, nil}").boots == []
  end

  test "boot-set mutants that tests run again are tried warm, then decided in the boot lane",
       %{run: run} do
    limits = results_of(run, GenserverApp.Limits)

    # A warm kill is never a verdict: every boot-set mutant is decided on a fresh worker.
    refute Enum.any?(run.results, fn {_id, r} -> r.selection == :warm_first end)
    boot = Enum.filter(limits, &(&1.selection == :boot))
    assert boot != [] and Enum.all?(boot, &(&1.worker == :boot))

    # limit/1's mutants are killed in the boot lane by its tests, after its control passed.
    assert Enum.any?(
             boot,
             &(&1.status == :killed and &1.control == :passed and
                 match?(%{file: "test/genserver_app/limits_test.exs"}, &1.killed_by))
           )

    # The greeter's code runs only at boot: none of its mutants was tried warm.
    refute Enum.any?(results_of(run, GenserverApp.Greeter), &(&1.reason =~ "on a warm worker"))
  end

  test "a warm kill that a real boot does not confirm is a survivor", %{run: run} do
    # window/1's test compares what boot kept with a fresh call: warm, boot ran the
    # original code and the test fails; with the mutant on from boot both sides agree.
    window = for m <- run.mutants, m.function == {:window, 1}, do: run.results[m.id]

    assert window != []
    assert Enum.all?(window, &(&1.status == :survived and &1.selection == :boot))
    assert Enum.any?(window, &(&1.reason =~ "killed it, so its tests ran first here"))
  end

  test "the run records its boot set: killed warm, run in the boot lane, struck", %{run: run} do
    lane = run.boot_lane
    boot = Enum.count(run.results, fn {_id, r} -> r.selection == :boot end)

    assert lane.boot_lane == boot and lane.boot_set == boot
    assert lane.warm_tried >= lane.warm_killed and lane.warm_killed > 0
    # window/1's warm kills are not confirmed by their strike.
    assert lane.strike_killed > 0 and lane.strike_killed < lane.warm_killed
    assert lane.concurrency == 2
    assert lane.reason =~ "2 at once"
  end

  test "the boot lane is a phase of its own and nothing is a harness error", %{run: run} do
    assert :boot_lane in Enum.map(run.phases, & &1.name)
    assert run.summary.counts.harness_error == 0 and run.summary.counts.pending == 0
    assert Enum.count(run.results, fn {_id, r} -> r.selection == :boot end) > 2
  end

  test "the greeter's mutants keep their status", %{run: run} do
    recorded = Map.new(run.results, fn {id, r} -> {id, {r.status, r.kill_kind}} end)
    Acceptance.assert_known(%{recorded: recorded}, @greeter_known)
  end

  test "the exit code follows the verdict", %{code: code, run: run} do
    assert code == run.summary.exit_code and code in [0, 1]
  end
end
