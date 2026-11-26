defmodule Mix.Tasks.JuggernautRunTest do
  @moduledoc """
  `mix juggernaut` and `mix juggernaut.check` end to end on a copy of
  `test/fixtures/plain_lib`: the real sandbox, pool, probe, baseline, jobs and store.
  The full run and the checks against it happen once, in order, in `setup_all` (a check
  resolves ids against the latest recorded run); the tests read their outcomes.
  """
  # Mix.shell/1 is global, so these tests run serially.
  use Juggernaut.IntegrationCase, async: false

  @moduletag :e2e

  alias Juggernaut.CLI
  alias Juggernaut.PoolHelpers
  alias Juggernaut.Store
  alias Juggernaut.Store.History
  alias Juggernaut.Store.Runs

  @moduletag timeout: 900_000
  @moduletag capture_log: true

  @core "lib/plain_lib/core.ex"

  setup_all do
    repo = Path.expand("../../..", __DIR__)
    fixture = Path.join(repo, "test/fixtures/plain_lib")
    root = Path.join(Mix.Project.build_path(), "fixture_run_plain_lib")
    File.rm_rf!(root)
    File.mkdir_p!(root)

    for name <- ~w(lib test mix.exs .juggernaut.exs),
        do: File.cp_r!(Path.join(fixture, name), Path.join(root, name))

    mix = root |> Path.join("mix.exs") |> File.read!()
    File.write!(Path.join(root, "mix.exs"), String.replace(mix, ~s("../../.."), inspect(repo)))
    File.cp!(Path.join(repo, "mix.lock"), Path.join(root, "mix.lock"))

    cover = PoolHelpers.cover_root!("run_plain_lib")
    Mix.shell(Mix.Shell.Process)

    on_exit(fn ->
      Mix.shell(Mix.Shell.IO)
      PoolHelpers.import_cover(cover)
    end)

    parent = self()

    ctx = %{
      env: %{},
      root: root,
      deps_path: Mix.Project.deps_path(),
      worker_opts: PoolHelpers.cover_opts(cover),
      progress: fn line -> send(parent, {:progress, line}) end
    }

    full = run(Mix.Tasks.Juggernaut, ~w(--full --workers 2 --format agent --seed 7), ctx)
    progress = drain(:progress)
    {:ok, recorded} = Runs.load(Store.root(root), {:latest, 0})
    killers = Juggernaut.Engine.killers(Store.root(root))

    killed = pick(recorded, :killed)
    survived = pick(recorded, :survived)

    %{
      root: root,
      ctx: ctx,
      full: full,
      progress: progress,
      recorded: recorded,
      killers: killers,
      killed: killed,
      survived: survived,
      check_killed: run(Mix.Tasks.Juggernaut.Check, [killed], ctx),
      check_survived: run(Mix.Tasks.Juggernaut.Check, [survived, "--format", "agent"], ctx),
      check_unknown: run(Mix.Tasks.Juggernaut.Check, ["fffffff"], ctx)
    }
  end

  defp run(task, argv, ctx) do
    code = CLI.run(task, argv, ctx)
    {code, drain(:info), drain(:error)}
  end

  defp drain(:progress) do
    receive do
      {:progress, line} -> [line | drain(:progress)]
    after
      0 -> []
    end
  end

  defp drain(kind) do
    receive do
      {:mix_shell, ^kind, [message]} -> [message | drain(kind)]
    after
      0 -> []
    end
  end

  # A core mutant of `core.ex` with that status.
  defp pick(run, status) do
    run.mutants
    |> Enum.filter(&(&1.file == @core and run.results[&1.id].status == status))
    |> Enum.map(& &1.id)
    |> Enum.sort()
    |> hd()
  end

  defp agent([json]), do: Jason.decode!(json)

  defp summary(context, argv) do
    {code, out, _err} =
      run(Mix.Tasks.Juggernaut, argv ++ ~w(--workers 2 --format agent), context.ctx)

    {code, agent(out)["summary"]}
  end

  test "a full gate run scores every mutant and fails the files below their thresholds",
       context do
    {code, out, []} = context.full
    document = agent(out)
    summary = document["summary"]

    assert code == 1 and summary["exit_code"] == 1 and summary["verdict"] == "fail"

    assert Map.take(summary["counts"], ~w(mutants ignored killed survived no_coverage pending)) ==
             %{
               "mutants" => 72,
               "ignored" => 3,
               "killed" => 27,
               "survived" => 9,
               "no_coverage" => 33,
               "pending" => 0
             }

    assert summary["counts"]["harness_error"] == 0
    assert summary["kill_kinds"]["assertion"] + summary["kill_kinds"]["exception"] == 27

    assert Enum.map(summary["failures"], &{&1["rule"], &1["file"]}) == [
             {"core", @core},
             {"changed", "lib/plain_lib/lookup.ex"},
             {"changed", "lib/plain_lib/text.ex"}
           ]

    ordered = Jason.decode!(hd(out), objects: :ordered_objects)
    phases = ordered["summary"]["durations_ms"]["phases"].values

    assert Enum.map(phases, &elem(&1, 0)) ==
             ~w(prepare plan mutate compile pool_boot probe mutants report)

    assert document["page"]["total"] == 42 and document["page"]["more"] == 22
    assert document["page"]["next"] =~ "--page 2"
    assert hd(document["survivors"])["core"] == true
  end

  test "every kill passed its control and the run is recorded", context do
    killed = for {_id, %{status: :killed} = result} <- context.recorded.results, do: result

    assert length(killed) == 27
    assert Enum.all?(killed, &(&1.control == :passed))
    assert Enum.all?(killed, &(&1.killed_by.file =~ "_test.exs" or &1.kill_kind != :assertion))
    assert context.recorded.seed == 7 and context.recorded.workers == 2

    records = History.read(Store.root(context.root)).records
    assert Enum.any?(records, &(&1["run_id"] == context.recorded.id and &1["verdict"] == "fail"))
  end

  test "phases are reported on stderr as they happen, and only the document on stdout",
       context do
    assert Enum.any?(context.progress, &String.starts_with?(&1, "phase compile "))
    assert Enum.any?(context.progress, &String.starts_with?(&1, "plan: 72 mutants in "))
    {_code, [_document], []} = context.full
  end

  test "--stream writes each event as it happens, ending with the agent document", context do
    {code, out, _err} =
      run(
        Mix.Tasks.Juggernaut,
        ["--files", @core | ~w(--workers 2 --stream --format agent)],
        context.ctx
      )

    events = out |> Enum.flat_map(&String.split(&1, "\n")) |> Enum.map(&Jason.decode!/1)
    assert Enum.all?(events, &(&1["v"] == 1 and &1["run_id"] == hd(events)["run_id"]))
    assert hd(events)["event"] == "run_started"
    assert Enum.any?(events, &(&1["event"] == "phase_finished" and &1["phase"] == "compile"))

    # A core survivor is reported once, when its reconfirmation has settled it.
    mutants = for %{"event" => "mutant"} = event <- events, do: event
    ids = Enum.map(mutants, & &1["id"])
    assert ids == Enum.uniq(ids) and length(ids) == 25

    survivors = for %{"event" => "survivor", "survivor" => s} <- events, do: s["id"]
    assert survivors != [] and Enum.all?(survivors, &(&1 in ids))

    assert [%{"event" => "run_finished"}, %{"event" => "report", "document" => doc}] =
             Enum.take(events, -2)

    assert code == doc["summary"]["exit_code"] and code == 1
  end

  test "check gives a killed mutant's kill and exit 0", context do
    {code, [out], _err} = context.check_killed
    assert code == 0
    assert out =~ "#{context.killed}: killed ("
  end

  test "check gives a survivor exit 1 and the agent document", context do
    {code, [json], _err} = context.check_survived
    document = Jason.decode!(json)

    assert code == 1 and document["kind"] == "check" and document["exit_code"] == 1
    assert [%{"id" => id, "status" => "survived", "tests_ran" => [_ | _]}] = document["mutants"]
    assert id == context.survived
  end

  test "the recorded killers are what the next run strikes with", context do
    recorded = context.recorded
    keys = Map.new(recorded.mutants, &{&1.id, &1.key})

    expected =
      for {id, %{status: :killed, killed_by: %{module: module, name: name}}} <- recorded.results,
          into: %{},
          do: {keys[id], {module, name}}

    assert map_size(expected) == 27
    assert context.killers == expected
  end

  test "check of an unknown id is exit 2", context do
    assert {2, [], ["error: unknown mutant id \"fffffff\""]} = context.check_unknown
  end

  test "--max-mutants runs the first N jobs and leaves the run incomplete", context do
    {code, summary} = summary(context, ["--files", @core, "--max-mutants", "3"])

    assert code == 1 and summary["verdict"] == "incomplete"
    assert summary["counts"]["pending"] == 22
    assert Enum.any?(summary["failures"], &(&1["rule"] == "incomplete"))
  end

  test "--budget 0 runs no mutant", context do
    {code, summary} = summary(context, ["--files", @core, "--budget", "0"])
    assert code == 1 and summary["counts"]["pending"] == 25
  end

  test "--fail-fast stops once a core mutant survives", context do
    {code, summary} = summary(context, ["--files", @core, "--fail-fast"])

    assert code == 1 and summary["verdict"] == "incomplete"
    assert summary["counts"]["survived"] >= 1 and summary["counts"]["pending"] >= 1
  end

  test "the inner lane is advisory and fails fast by default", context do
    {code, summary} = summary(context, ["--lane", "inner", "--files", "lib/plain_lib/text.ex"])

    assert code == 1 and summary["advisory"] == true and summary["lane"] == "inner"
    assert summary["counts"]["pending"] >= 1
  end

  test "an unknown format is a usage error naming every format", context do
    assert {2, [], [error]} = run(Mix.Tasks.Juggernaut, ~w(--full --format yaml), context.ctx)
    assert error =~ "--format: expected one of human, agent, json, markdown, github"
  end
end
