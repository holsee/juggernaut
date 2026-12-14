defmodule Juggernaut.View.MTE do
  @moduledoc """
  The mutation-testing-elements report (`--format json`, design notes §5.4), schema
  version 2, the format Stryker and Mutare write (deps:mutation-testing-elements).

  Files are keyed by their path relative to the project root, each with its whole
  original source (from the `sources` option; empty when not given) and its mutants.
  Mutant ids are the short ids, so every mutant serialises differently (`uniqueItems`).
  Statuses:

  | Juggernaut | Schema |
  | --- | --- |
  | killed (`assertion`, `exception`) | `Killed` |
  | killed (`timeout`) | `Timeout` |
  | killed (`crash`) | `Killed`, `statusReason` the crash |
  | killed (`boot`) | `Killed`, `static: true`, `statusReason` the start failure |
  | `survived`, `no_coverage` | `Survived`, `NoCoverage` |
  | `ignored`, `equivalent` | `Ignored`, `statusReason` the reason |
  | `compile_error` | `CompileError`, `statusReason` the reason; also `invalid_mutants` |
  | `harness_error` | `RuntimeError`, `statusReason` the diagnostic |
  | `unproven` | `Pending`, `statusReason` why it was not decided |
  | `pending`, or no result | `Pending` |

  Juggernaut's own fields go in one `juggernaut` object per mutant (`key`, `kill_kind`,
  `test_lane`, `selection`, `reused_from`, `worker`, `origin`, and for a harness error its
  `category` and `retry`): `test_lane` is `"integration"` for a kill only an integration
  test made, and `origin` says why an unproven mutant was not decided (`nil` otherwise).
  A top-level `juggernaut` object holds the run's `run_id`, `verdict`, `exit_code`,
  `error` (the agent summary's: a harness error's kind, `null` without one), so a report
  kept with `--output` says what kind of exit 3 it was, and `unmatched_core` (the agent
  summary's scope's: the core patterns that named no source file, `[]` when none), and
  `unscored_core` (as in that scope: the core files planned whole that scored no mutant,
  `[]` when none), and `invalid_mutants` (as the agent document lists them: the mutants
  the build could not include, HOL-382, each also in `files` as `CompileError`), and `new_ignores`
  and `new_ignores_since` (as in the agent summary). In the report of a check it also holds
  `unfinished_run` when a run left no record (`Juggernaut.View.Unfinished`). The `error` is
  not put in `statusReason`, which on a kill
  reads as a doubt (`Juggernaut.Import.MTE`). `thresholds` are `high` and `low`, both the
  configured `changed` threshold (as Mutare writes a single minimum score); `performance`
  comes from the recorded phase clocks; optional fields without a value are left out.
  `testFiles` lists each test once by its id and name: the tests a `for` loop defines on
  one line share their `file:line` id, so each is listed with that id and its own name,
  and a `killedBy` or `coveredBy` id names every test on that line (the schema does not
  require test ids to be unique).

  Options: see `Juggernaut.View` (`thresholds`, `sources`, `ci`).
  """

  alias Juggernaut.Error
  alias Juggernaut.Mutant
  alias Juggernaut.Result
  alias Juggernaut.Run
  alias Juggernaut.Summary
  alias Juggernaut.TestRef
  alias Juggernaut.View
  alias Juggernaut.View.Agent
  alias Juggernaut.View.JSON
  alias Juggernaut.View.Unfinished

  @setup_phases ~w(prepare config plan mutate sync compile pool_boot)
  @initial_phases ~w(probe)
  @mutation_phases ~w(mutants boot_lane)

  @doc "The report of `run` as compact JSON, followed by a newline."
  @spec render(Run.t(), keyword() | View.options()) :: iodata()
  def render(%Run{} = run, opts), do: [JSON.encode!(document(run, opts)), ?\n]

  @doc "The report of `run`."
  @spec document(Run.t(), keyword() | View.options()) :: Jason.OrderedObject.t()
  def document(%Run{} = run, opts) do
    opts = View.options!(opts)
    threshold = opts.thresholds[:changed]

    JSON.object([
      {"schemaVersion", "2"},
      {"thresholds", JSON.object([{"high", threshold}, {"low", threshold}])},
      {"files", files(run, opts.sources)},
      {"testFiles", test_files(run)},
      {"performance", performance(run)},
      {"framework", JSON.object([{"name", "Juggernaut"}, {"version", run.version}])},
      {"system", JSON.object([{"ci", opts.ci}])},
      {"config", config(run)},
      {"juggernaut", outcome(run, opts)}
    ])
  end

  # Juggernaut's own top-level fields: the run, its verdict and exit code, the kind of its
  # harness errors (`View.Agent.error/1`, null without one), so a document kept with
  # `--output` says what an exit 3 was, and the core patterns that named nothing.
  defp outcome(%Run{} = run, opts) do
    summary = run.summary || %Summary{verdict: nil, exit_code: nil}

    JSON.object(
      [
        {"run_id", run.id},
        {"verdict", summary.verdict},
        {"exit_code", summary.exit_code},
        {"error", Agent.error(View.harness_error(run.mutants, run.results))},
        {"unmatched_core", View.unmatched_core(run)},
        {"unscored_core", View.unscored_core(run)},
        {"widened", View.widened(run)},
        {"followed_by_name", View.followed_by_name_document(run)},
        {"invalid_mutants", Agent.invalid_mutants(run)}
      ] ++
        View.index_moved_aside_fields(run) ++
        Unfinished.fields(opts.unfinished_run) ++ Agent.new_ignores(summary)
    )
  end

  @doc "The schema status of a result (`nil`: not run, `Pending`)."
  @spec status(Result.t() | nil) :: String.t()
  def status(%Result{status: :killed, kill_kind: :timeout}), do: "Timeout"
  def status(%Result{status: :killed}), do: "Killed"
  def status(%Result{status: :survived}), do: "Survived"
  def status(%Result{status: :no_coverage}), do: "NoCoverage"
  def status(%Result{status: status}) when status in [:ignored, :equivalent], do: "Ignored"
  def status(%Result{status: :compile_error}), do: "CompileError"
  def status(%Result{status: :harness_error}), do: "RuntimeError"
  def status(_pending), do: "Pending"

  defp files(run, sources) do
    run.mutants
    |> Enum.group_by(& &1.file)
    |> Enum.sort()
    |> Enum.map(fn {file, mutants} ->
      {file,
       JSON.object([
         {"language", "elixir"},
         {"source", Map.get(sources, file, "")},
         {"mutants", Enum.map(mutants, &mutant(&1, Map.get(run.results, &1.id)))}
       ])}
    end)
    |> JSON.object()
  end

  defp mutant(%Mutant{} = mutant, nil),
    do: mutant(mutant, %Result{mutant_id: mutant.id, status: :pending})

  defp mutant(%Mutant{} = mutant, %Result{} = result) do
    tests = result.tests

    present([
      {"id", mutant.id},
      {"mutatorName", Atom.to_string(mutant.operator)},
      {"replacement", mutant.replacement},
      {"description", description(mutant)},
      {"location", location(mutant.location)},
      {"status", status(result)},
      {"statusReason", reason(mutant, result)},
      {"static", static(result)},
      {"killedBy", killed_by(result)},
      {"coveredBy", if(tests == [], do: nil, else: tests |> Enum.map(& &1.id) |> Enum.uniq())},
      {"testsCompleted", tests_completed(tests)},
      {"duration", if(result.status == :pending, do: nil, else: result.duration_ms)},
      {"juggernaut", extension(mutant, result)}
    ])
  end

  defp present(pairs), do: pairs |> Enum.reject(&is_nil(elem(&1, 1))) |> JSON.object()

  defp description(%Mutant{operator: operator, variant: nil}), do: "#{operator}"
  defp description(%Mutant{operator: operator, variant: variant}), do: "#{operator}:#{variant}"

  defp location(%{start: {start_line, start_column}, end: {end_line, end_column}}) do
    JSON.object([
      {"start", JSON.object([{"line", start_line}, {"column", start_column}])},
      {"end", JSON.object([{"line", end_line}, {"column", end_column}])}
    ])
  end

  defp reason(_mutant, %Result{status: :killed, kill_kind: :crash} = result),
    do: result.reason || "the worker crashed with the mutant active"

  defp reason(_mutant, %Result{status: :killed, kill_kind: :boot} = result),
    do: result.reason || "the application did not start with the mutant active"

  defp reason(mutant, %Result{status: status} = result) when status in [:ignored, :equivalent],
    do: result.reason || (mutant.ignore && mutant.ignore.reason) || "#{status}"

  defp reason(_mutant, %Result{status: status} = result)
       when status in [:compile_error, :unproven, :harness_error],
       do: result.reason

  defp reason(_mutant, _result), do: nil

  defp static(%Result{status: :killed, kill_kind: :boot}), do: true
  defp static(_result), do: nil

  defp killed_by(%Result{status: :killed, killed_by: %TestRef{id: id}}), do: [id]
  defp killed_by(_result), do: nil

  defp tests_completed([]), do: nil
  defp tests_completed(tests), do: Enum.count(tests, &(&1.outcome in [:passed, :failed]))

  defp extension(mutant, result) do
    JSON.object(
      [
        {"key", mutant.key},
        {"kill_kind", result.kill_kind},
        {"test_lane", result.test_lane},
        {"selection", result.selection},
        {"reused_from", result.reused_from},
        {"worker", result.worker},
        {"origin", result.origin}
      ] ++ harness_error(result)
    )
  end

  # A harness error's category and whether a retry can help (`Error.reason_category/1`).
  defp harness_error(%Result{status: :harness_error, reason: reason}) do
    {category, retry} = Error.reason_category(reason)
    [{"category", category}, {"retry", retry}]
  end

  defp harness_error(_result), do: []

  defp test_files(run) do
    run.results
    |> Map.values()
    |> Enum.flat_map(fn result -> result.tests ++ List.wrap(result.killed_by) end)
    |> Enum.uniq_by(&{&1.id, &1.name})
    |> Enum.group_by(& &1.file)
    |> Enum.sort()
    |> Enum.map(fn {file, tests} ->
      {file,
       JSON.object([
         {"tests", tests |> Enum.sort_by(&{&1.line, &1.id, &1.name}) |> Enum.map(&test/1)}
       ])}
    end)
    |> JSON.object()
  end

  defp test(%TestRef{} = test) do
    JSON.object([
      {"id", test.id},
      {"name", Atom.to_string(test.name)},
      {"location", JSON.object([{"start", JSON.object([{"line", test.line}, {"column", 1}])}])}
    ])
  end

  defp performance(run) do
    phases = View.phases(run)

    sum = fn names ->
      for {name, ms} <- phases, name in names, reduce: 0, do: (acc -> acc + ms)
    end

    JSON.object([
      {"setup", sum.(@setup_phases)},
      {"initialRun", sum.(@initial_phases)},
      {"mutation", sum.(@mutation_phases)}
    ])
  end

  defp config(run) do
    JSON.object([
      {"run_id", run.id},
      {"lane", run.lane},
      {"scope", run.scope.kind},
      {"base", run.scope.ref},
      {"commit", run.commit},
      {"dirty", run.dirty?},
      {"seed", run.seed},
      {"config_fingerprint", run.config_fingerprint}
    ])
  end
end
