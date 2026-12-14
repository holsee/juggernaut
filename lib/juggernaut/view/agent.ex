defmodule Juggernaut.View.Agent do
  @moduledoc """
  The agent format (`--format agent`, see the [agent output guide](agent-output.md)): one
  compact JSON document, format 1, summary first, then one page of survivors, then where
  the page sits.

  Keys keep the documented order and are never renamed or removed within format 1; new
  keys may be added. Every survivor carries what an agent needs to write the missing
  test: the diff, a source excerpt, the tests that ran and passed (with `file:line`), the
  nearest miss, a suggested test file and the command that re-checks the mutant. A page
  never hides survivors silently: `page.more` counts the rest and `page.next` is the
  command that shows them.

  After `not_scored`, `invalid_mutants` lists every mutant the build could not include
  (HOL-382), each also in `not_scored` with the status `compile_error`, and in no score:
  its `cause` is `rejected` when the compiler rejected it (in plain Elixir a mutator bug
  to report; in a macro's own language, a macro to list in `raw_calls`) or `limit` when
  the build cannot include it by design (a macro body, say). Then `integration_only` lists
  every mutant killed only by integration tests (`Juggernaut.View.integration_only/2`),
  never paged: each `id`, `core`, `file`, `line`, `function`, `operator`, `variant` and
  `killed_by` (the killing test's `file:line`). They count as killed
  (`summary.counts.integration_only`); each is a place where no unit test catches the
  change.

  Options: see `Juggernaut.View`.
  """

  alias Juggernaut.Cache
  alias Juggernaut.Error
  alias Juggernaut.Mutant
  alias Juggernaut.Result
  alias Juggernaut.Run
  alias Juggernaut.Summary
  alias Juggernaut.TestRef
  alias Juggernaut.View
  alias Juggernaut.View.JSON

  @format 1
  @reuse_basis "recorded durations of the reused results"

  @doc "The agent document of `run` followed by a newline."
  @spec render(Run.t(), keyword() | View.options()) :: iodata()
  def render(%Run{} = run, opts), do: [JSON.encode!(document(run, opts)), ?\n]

  @doc "The agent document of `run` (`kind: run`)."
  @spec document(Run.t(), keyword() | View.options()) :: Jason.OrderedObject.t()
  def document(%Run{} = run, opts) do
    opts = View.options!(opts)
    {shown, page} = run |> View.survivors(opts) |> View.page(opts.page, opts.per_page)

    JSON.object([
      {"format", @format},
      {"kind", "run"},
      {"summary", summary(run, opts)},
      {"survivors", Enum.map(shown, fn {m, r, status} -> survivor(m, r, status, opts) end)},
      {"not_scored", not_scored(run)},
      {"invalid_mutants", invalid_mutants(run)},
      {"integration_only", integration_only(run, opts)},
      {"page", page(run, page)}
    ])
  end

  @doc "The summary object of `run` (`summary` in the document)."
  @spec summary(Run.t(), keyword() | View.options()) :: Jason.OrderedObject.t()
  def summary(%Run{} = run, opts) do
    opts = View.options!(opts)
    summary = run.summary || %Summary{verdict: nil, exit_code: nil}

    JSON.object(
      [
        {"run_id", run.id},
        {"verdict", summary.verdict},
        {"exit_code", summary.exit_code},
        {"advisory", summary.advisory?},
        {"error", error(View.harness_error(run.mutants, run.results))},
        {"lane", run.lane},
        {"scope", scope(run)},
        {"commit", run.commit},
        {"dirty", run.dirty?},
        {"seed", run.seed},
        {"counts", ordered(summary.counts, Summary.count_keys())},
        {"kill_kinds", ordered(summary.kill_kinds, Result.kill_kinds())},
        {"signal_deaths", signal_deaths(summary.signal_deaths)},
        {"score", score(summary.score)},
        {"thresholds", thresholds(opts.thresholds)},
        {"failures", Enum.map(summary.failures, &failure/1)}
      ] ++
        new_ignores(summary) ++
        [
          {"triage_claims", Enum.map(summary.triage_claims, &claim/1)},
          {"weakening", Enum.map(summary.weakening, &weakening/1)},
          {"durations_ms", durations(run, summary)},
          {"reused", reused(summary.reused)},
          {"cache_written", cache_written(summary.cache_written)},
          {"recycles", length(run.recycles)}
        ]
    )
  end

  @doc """
  The new ignore comments of `summary` and what they were compared with (HOL-597), as the
  agent and JSON documents hold them.
  """
  @spec new_ignores(Summary.t()) :: [{String.t(), term()}]
  def new_ignores(%Summary{} = summary) do
    [
      {"new_ignores", Enum.map(summary.new_ignores, &sorted/1)},
      {"new_ignores_since", since(summary.new_ignores_since)}
    ]
  end

  defp since(nil), do: nil

  defp since(since),
    do: JSON.object(for key <- ["commit", "basis", "run_id"], do: {key, since[key]})

  # Most deaths first, then by name, so the object reads in a stable order.
  defp signal_deaths(deaths) do
    deaths
    |> Enum.sort_by(fn {signal, n} -> {-n, signal} end)
    |> JSON.object()
  end

  @doc """
  The survivor object of one mutant (also the mutant object of `check` and `explain`).
  `status` is how it is listed (`View.survivor_status/2`), else the result's status.
  """
  @spec survivor(
          Mutant.t(),
          Result.t(),
          View.survivor_status() | Result.status(),
          keyword() | View.options()
        ) ::
          Jason.OrderedObject.t()
  def survivor(%Mutant{} = mutant, %Result{} = result, status, opts) do
    opts = View.options!(opts)
    {line, column} = mutant.location.start

    JSON.object([
      {"id", mutant.id},
      {"status", status},
      {"core", mutant.core?},
      {"file", mutant.file},
      {"line", line},
      {"column", column},
      {"function", Mutant.mfa(mutant)},
      {"operator", mutant.operator},
      {"variant", mutant.variant},
      {"diff", mutant.diff},
      {"excerpt", excerpt(View.excerpt(mutant, opts.sources))},
      {"selection", result.selection},
      {"selection_reason", selection_reason(result)},
      {"tests_ran", Enum.map(result.tests, &test_ran/1)},
      {"nearest_miss", nearest_miss(result.nearest_miss)},
      {"suggested_test_file", View.suggested_test_file(mutant, result, opts.test_files)},
      {"verify", View.verify_command(mutant.id, :agent)}
    ])
  end

  @doc """
  One mutant and its full result, whatever its status (the mutant object of `check`): the
  survivor fields, the kill (kind, killing test, control), the reason and the job time.
  """
  @spec mutant(Mutant.t(), Result.t()) :: Jason.OrderedObject.t()
  def mutant(%Mutant{} = mutant, %Result{} = result) do
    {line, column} = mutant.location.start

    JSON.object([
      {"id", mutant.id},
      {"status", result.status},
      {"kill_kind", result.kill_kind},
      {"test_lane", result.test_lane},
      {"core", mutant.core?},
      {"file", mutant.file},
      {"line", line},
      {"column", column},
      {"function", Mutant.mfa(mutant)},
      {"operator", mutant.operator},
      {"variant", mutant.variant},
      {"diff", mutant.diff},
      {"selection", result.selection},
      {"reason", result.reason},
      {"killed_by", result.killed_by && result.killed_by.id},
      {"control", result.control},
      {"control_failure", result.control_failure},
      {"tests_ran", Enum.map(result.tests, &test_outcome/1)},
      {"duration_ms", result.duration_ms},
      {"verify", View.verify_command(mutant.id, :agent)}
    ])
  end

  defp test_outcome(%TestRef{} = test) do
    JSON.object([
      {"id", test.id},
      {"name", Atom.to_string(test.name)},
      {"ms", test.duration_ms},
      {"outcome", test.outcome}
    ])
  end

  # `index_moved_aside` only when the run moved a coverage index aside (HOL-320), so a
  # document of any other run is as 0.6.0 wrote it.
  defp scope(%Run{scope: scope} = run) do
    JSON.object(
      [
        {"kind", scope.kind},
        {"base", scope.ref},
        {"files", mutated_files(run)},
        {"core", Map.get(scope, :core, false)},
        {"unmatched_core", View.unmatched_core(run)},
        {"unscored_core", View.unscored_core(run)},
        {"widened", View.widened(run)},
        {"followed_by_name", View.followed_by_name_document(run)}
      ] ++ View.index_moved_aside_fields(run)
    )
  end

  # The files with mutants, whatever the scope (only a `--files` scope lists files).
  defp mutated_files(%Run{mutants: mutants}),
    do: mutants |> Enum.map(& &1.file) |> Enum.uniq() |> length()

  # Every mutant that ran into trouble or did not run, with its reason, so an agent that
  # gets exit 3 (or an incomplete run) sees which mutants and why. Never paged or cut. An
  # invalid mutant (`compile_error`) is also listed in `invalid_mutants/1`.
  defp not_scored(%Run{mutants: mutants, results: results}) do
    for mutant <- mutants,
        %Result{status: status} = result <- [results[mutant.id]],
        status in [:harness_error, :compile_error, :unproven, :pending] do
      JSON.object([
        {"id", mutant.id},
        {"status", status},
        {"file", mutant.file},
        {"line", Mutant.line(mutant)},
        {"function", Mutant.mfa(mutant)},
        {"operator", mutant.operator},
        {"reason", result.reason},
        {"origin", result.origin}
        | kind(result) ++ [{"control_failure", result.control_failure}]
      ])
    end
  end

  @doc """
  The invalid mutants of `run` (`View.invalid_mutants/1`, HOL-382) as the agent and JSON
  documents list them: `id`, `file`, `line`, `function`, `operator`, `variant`,
  `original`, `replacement`, `cause` (`rejected`: the compiler rejected it, a mutator bug
  or a macro for `raw_calls`; `limit`: the build cannot include it by design,
  `View.invalid_cause/1`) and `reason` (the compiler's error, or the limit). Never paged
  or cut.
  """
  @spec invalid_mutants(Run.t()) :: [Jason.OrderedObject.t()]
  def invalid_mutants(%Run{} = run) do
    for {mutant, result} <- View.invalid_mutants(run) do
      JSON.object([
        {"id", mutant.id},
        {"file", mutant.file},
        {"line", Mutant.line(mutant)},
        {"function", Mutant.mfa(mutant)},
        {"operator", mutant.operator},
        {"variant", mutant.variant},
        {"original", mutant.original},
        {"replacement", mutant.replacement},
        {"cause", View.invalid_cause(result)},
        {"reason", result.reason}
      ])
    end
  end

  # A harness error's category and whether a retry can help; null for the others.
  defp kind(%Result{status: :harness_error, reason: reason}) do
    {category, retry} = Error.reason_category(reason)
    [{"category", category}, {"retry", retry}]
  end

  defp kind(_result), do: [{"category", nil}, {"retry", nil}]

  @doc "The `error` object of a summary or a check (`View.harness_error/2`), or `nil`."
  @spec error(map() | nil) :: Jason.OrderedObject.t() | nil
  def error(nil), do: nil

  def error(%{category: category, retry: retry, message: message}),
    do: JSON.object([{"category", category}, {"retry", retry}, {"message", message}])

  defp integration_only(run, opts) do
    for {mutant, result} <- View.integration_only(run, opts) do
      JSON.object([
        {"id", mutant.id},
        {"core", mutant.core?},
        {"file", mutant.file},
        {"line", Mutant.line(mutant)},
        {"function", Mutant.mfa(mutant)},
        {"operator", mutant.operator},
        {"variant", mutant.variant},
        {"killed_by", result.killed_by && result.killed_by.id}
      ])
    end
  end

  defp claim(claim),
    do: JSON.object(for key <- ~w(id core acked state reason by), do: {key, claim[key]})

  defp weakening(finding),
    do: JSON.object(for key <- ~w(kind file detail commit), do: {key, finding[key]})

  defp ordered(map, keys),
    do: JSON.object(Enum.map(keys, &{Atom.to_string(&1), Map.get(map, &1, 0)}))

  defp score(score) do
    files = score |> Map.get(:files, %{}) |> Enum.sort()
    JSON.object([{"run", score[:run]}, {"core", score[:core]}, {"files", JSON.object(files)}])
  end

  defp thresholds(thresholds) do
    JSON.object([
      {"core", thresholds[:core]},
      {"changed", thresholds[:changed]},
      {"per", thresholds[:per]}
    ])
  end

  defp failure(failure) do
    JSON.object([
      {"rule", failure.rule},
      {"file", failure[:file]},
      {"mutant_id", failure[:mutant_id]},
      {"score", failure[:score]},
      {"threshold", failure[:threshold]}
    ])
  end

  defp sorted(map), do: map |> Enum.sort() |> JSON.object()

  defp durations(run, summary) do
    JSON.object([{"wall", summary.wall_ms}, {"phases", JSON.object(View.phases(run))}])
  end

  defp reused(reused) do
    JSON.object([
      {"results", reused.results},
      {"recorded_ms", reused.recorded_ms},
      {"basis", @reuse_basis},
      {"miss", miss(Map.get(reused, :miss))},
      {"verify", verify(Map.get(reused, :verify))}
    ])
  end

  # What the gate run did with the cached kills, nil when it verified none.
  defp verify(nil), do: nil

  defp verify(counts),
    do:
      JSON.object(
        for key <- [:verified, :remeasured, :failed, :errors],
            do: {Atom.to_string(key), counts[key]}
      )

  defp miss(nil), do: nil

  defp miss(miss) do
    mutants =
      for reason <- Cache.misses(),
          count = Map.get(miss.mutants, reason),
          count,
          do: {Atom.to_string(reason), count}

    JSON.object([
      {"globals", miss.globals},
      {"mutants", JSON.object(mutants)},
      {"unkeyed", miss.unkeyed}
    ])
  end

  defp cache_written(nil), do: nil

  defp cache_written(written) do
    JSON.object([
      {"written", written.written},
      {"entries", written.entries},
      {"reason", written.reason}
    ])
  end

  # Why the job ran the tests it ran: the result's own reason, for a survivor or a
  # NoCoverage only, whatever its selection (`nil` when the result has none, as a `tests`
  # selection from `Juggernaut.Coverage.Selection` has none); `nil` for every other status.
  defp selection_reason(%{status: status, reason: reason})
       when status in [:survived, :no_coverage],
       do: reason

  defp selection_reason(_result), do: nil

  defp excerpt(nil), do: nil

  defp excerpt(%{start_line: start, lines: lines}),
    do: JSON.object([{"start_line", start}, {"lines", lines}])

  defp test_ran(%TestRef{} = test) do
    JSON.object([
      {"id", test.id},
      {"name", Atom.to_string(test.name)},
      {"ms", test.duration_ms},
      {"passed", test.outcome == :passed}
    ])
  end

  defp nearest_miss(nil), do: nil

  defp nearest_miss(%{test: test, site_hits: hits}),
    do: JSON.object([{"test", test}, {"site_hits", hits}])

  defp page(run, page) do
    next = if page.more > 0, do: View.next_page_command(run.id, page, :agent)

    JSON.object([
      {"page", page.page},
      {"per_page", page.per_page},
      {"total", page.total},
      {"more", page.more},
      {"next", next}
    ])
  end
end
