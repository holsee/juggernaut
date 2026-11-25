defmodule Mix.Tasks.JuggernautMemoRunTest do
  @moduledoc """
  Warm workers and state a job leaves behind, end to end on a copy of
  `test/fixtures/memo_app`, with one worker so that every job runs on a VM earlier jobs
  used. `MemoApp.Math.compute/1` is memoised in a public ETS table the app owns and
  `scale/1` in a server's state; the baseline and the probe fill both memos with the
  right values before any mutant runs.

  Every mutant of `math.ex` must be killed: the public table is put back as it was at
  boot after each job, so a `compute/1` mutant computes; the server's state cannot be put
  back, so a `scale/1` survivor found on a worker holding it runs again on a fresh one,
  and the control after a kill, which finds the mutant's wrong value in the memo, runs
  again on a fresh worker before anything is written there. `aa_weak_test.exs`, probed
  first, fills the server's memo without checking a value: `cache_test.exs`, whose probe
  job then starts on a worker holding it, is probed again on a fresh one, so its tests
  are selected for the `scale/1` mutants and kill them.
  """
  # Mix.shell/1 is global, so these tests run serially.
  use Juggernaut.IntegrationCase, async: false

  @moduletag :e2e

  alias Juggernaut.CLI
  alias Juggernaut.PoolHelpers
  alias Juggernaut.Store
  alias Juggernaut.Store.Runs

  @moduletag timeout: 900_000
  @moduletag capture_log: true

  @math "lib/memo_app/math.ex"

  setup_all do
    repo = Path.expand("../../..", __DIR__)
    fixture = Path.join(repo, "test/fixtures/memo_app")
    root = Path.join(Mix.Project.build_path(), "fixture_run_memo_app")
    File.rm_rf!(root)
    File.mkdir_p!(root)

    for name <- ~w(lib test mix.exs .juggernaut.exs),
        do: File.cp_r!(Path.join(fixture, name), Path.join(root, name))

    mix = root |> Path.join("mix.exs") |> File.read!()
    File.write!(Path.join(root, "mix.exs"), String.replace(mix, ~s("../../.."), inspect(repo)))
    File.cp!(Path.join(repo, "mix.lock"), Path.join(root, "mix.lock"))

    cover = PoolHelpers.cover_root!("run_memo_app")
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

    argv = ~w(--files #{@math} --workers 1 --no-cache --format agent --seed 7)
    code = CLI.run(Mix.Tasks.Juggernaut, argv, ctx)
    [json] = drain(:info)
    _errors = drain(:error)
    {:ok, recorded} = Runs.load(Store.root(root), {:latest, 0})

    %{code: code, summary: Jason.decode!(json)["summary"], recorded: recorded}
  end

  defp drain(kind) do
    receive do
      {:mix_shell, ^kind, [message]} -> [message | drain(kind)]
    after
      0 -> []
    end
  end

  defp results(recorded, fun) do
    for mutant <- recorded.mutants,
        mutant.file == @math and elem(mutant.function, 0) == fun,
        do: {mutant.id, recorded.results[mutant.id]}
  end

  test "every mutant of the memoised functions is killed, and the gate passes", context do
    assert context.code == 0
    assert context.summary["verdict"] == "pass"
    assert context.summary["counts"]["harness_error"] == 0
    assert context.summary["counts"]["survived"] == 0

    for fun <- [:compute, :scale] do
      results = results(context.recorded, fun)
      assert results != []

      for {id, result} <- results,
          do: assert(result.status == :killed, "#{id}: #{inspect(result)}")
    end
  end

  test "a kill in the public-table memo passes its control on the warm worker", context do
    for {_id, result} <- results(context.recorded, :compute),
        do: assert(result.control == :passed)
  end

  test "a kill in the server memo is controlled on a fresh worker", context do
    for {_id, result} <- results(context.recorded, :scale),
        do: assert(result.control == :recovered)
  end

  test "a probe job that started holding the server's memo ran again on a fresh worker",
       context do
    assert Enum.any?(
             context.recorded.recycles,
             &(&1.reason =~ "a probe job on a worker holding earlier jobs' state")
           )

    # The weak file kills only the mutants that stop giving an integer; the others need
    # the file probed again.
    killers =
      for {_id, %{killed_by: %{file: file}}} <- results(context.recorded, :scale),
          uniq: true,
          do: file

    assert "test/memo_app/cache_test.exs" in killers
  end
end
