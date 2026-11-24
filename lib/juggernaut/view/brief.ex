defmodule Juggernaut.View.Brief do
  @moduledoc """
  The output of `mix juggernaut` and `mix juggernaut.check` until the full views
  (`Juggernaut.View.Human`, `Juggernaut.View.Agent`, V1) are merged: a plain-text
  summary, and the agent document (`DESIGN.md` §5.2) with its summary, survivors and
  page, keys in a stable order. `not_scored` lists every `harness_error`, `compile_error`
  and `pending` mutant with its reason; `mix juggernaut.survivors` (`page.next`) pages the
  rest of the survivors.

  Progress lines (`progress/1`) go to stderr as they happen: each phase with its clock,
  each survivor as it arrives. No redraws, so the output reads the same on a terminal
  and in a log.

  Not here yet (V1): the survivor's function excerpt, nearest miss and suggested test
  file, the NDJSON stream, markdown, GitHub annotations and the mutation-testing-elements
  export.
  """

  alias Juggernaut.Mutant
  alias Juggernaut.MutantId
  alias Juggernaut.Result
  alias Juggernaut.Run

  @shown 60

  @doc "A progress line for an engine event, or `nil` for none."
  @spec progress(term()) :: String.t() | nil
  def progress({:phase, name, ms}), do: "phase #{name}: #{ms} ms"

  def progress({:result, %Result{status: status} = result, %Mutant{} = mutant})
      when status in [:survived, :no_coverage, :harness_error] do
    "#{status} #{mutant.id} #{location(mutant)}" <> reason(result)
  end

  def progress(_event), do: nil

  defp reason(%Result{reason: nil}), do: ""
  defp reason(%Result{reason: reason}), do: " (#{reason})"

  @doc """
  The survivors of a run: survived and uncovered mutants (and, under `timeouts:
  :survived`, timeout kills), core first, then by file and line.
  """
  @spec survivors(Run.t(), keyword()) :: [{Mutant.t(), Result.t()}]
  def survivors(%Run{} = run, opts \\ []) do
    timeouts? = Keyword.get(opts, :timeouts, :killed) == :survived

    for mutant <- run.mutants,
        result <- [run.results[mutant.id]],
        survivor?(result, timeouts?) do
      {mutant, result}
    end
    |> Enum.sort_by(fn {mutant, _result} ->
      {not mutant.core?, mutant.file, Mutant.line(mutant), mutant.id}
    end)
  end

  defp survivor?(%Result{status: status}, _timeouts?) when status in [:survived, :no_coverage],
    do: true

  defp survivor?(%Result{status: :killed, kill_kind: :timeout}, true), do: true
  defp survivor?(_result_or_nil, _timeouts?), do: false

  @doc "The human summary of a finished run. Options: `:page`, `:per_page`, `:timeouts`."
  @spec human(Run.t(), keyword()) :: String.t()
  def human(%Run{summary: summary} = run, opts) do
    survivors = survivors(run, opts)
    {shown, page} = page(survivors, opts)

    [
      "Run #{run.id}: #{run.lane} lane, #{run.scope.kind} scope, " <>
        "#{files(run)} files, seed #{run.seed}, #{checkout(run)}",
      counts_line(summary.counts),
      "Kill kinds: " <> pairs(summary.kill_kinds, Result.kill_kinds()),
      "Score: run #{score(summary.score.run)}, core #{score(summary.score.core)}",
      Enum.map(Enum.sort(summary.score.files), fn {file, score} ->
        "  #{file}  #{score(score)}"
      end),
      survivors_lines(shown, page),
      reuse_lines(summary),
      "Phases (ms): " <>
        Enum.map_join(run.phases, ", ", &"#{&1.name} #{&1.duration_ms}") <>
        "; wall #{summary.wall_ms}",
      verdict_lines(summary)
    ]
    |> List.flatten()
    |> Enum.join("\n")
  end

  defp files(run), do: run.mutants |> Enum.map(& &1.file) |> Enum.uniq() |> length()

  defp checkout(%Run{commit: nil}), do: "no commit"
  defp checkout(%Run{commit: commit, dirty?: true}), do: "commit #{commit} (dirty)"
  defp checkout(%Run{commit: commit}), do: "commit #{commit}"

  defp counts_line(counts) do
    "Mutants #{counts.mutants}: " <>
      pairs(counts, [
        :killed,
        :survived,
        :no_coverage,
        :ignored,
        :equivalent,
        :compile_error,
        :harness_error,
        :pending
      ])
  end

  defp pairs(map, keys), do: Enum.map_join(keys, ", ", &"#{&1} #{Map.get(map, &1, 0)}")

  defp score(nil), do: "-"
  defp score(score), do: :erlang.float_to_binary(score * 1.0, decimals: 1)

  defp survivors_lines([], _page), do: []

  defp survivors_lines(shown, page) do
    [
      "Survivors (#{page.total}, page #{page.page}):"
      | Enum.map(shown, fn {mutant, result} ->
          "  #{mutant.id}  #{location(mutant)}  #{change(mutant)}  [#{result.status}, " <>
            "selection #{result.selection}]"
        end)
    ] ++ more(page)
  end

  # Reused results (time saved is only ever their recorded durations, and says so),
  # triage claims and weakened tests.
  defp reuse_lines(summary) do
    reused(summary.reused) ++
      Enum.map(summary.triage_claims, &claim_line/1) ++
      Enum.map(summary.weakening, &weakening_line/1)
  end

  defp reused(%{results: 0}), do: []

  defp reused(%{results: n, recorded_ms: ms}),
    do: [
      "Reused #{n} results (recorded run time #{:erlang.float_to_binary(ms / 1000, decimals: 1)} s)"
    ]

  defp claim_line(%{"state" => "unacked"} = claim),
    do: "Triage: #{claim["id"]} claimed equivalent, not applied: core, needs a human's --ack"

  defp claim_line(%{"state" => "lapsed"} = claim),
    do: "Triage: #{claim["id"]} claim lapsed (its function changed); the mutant ran"

  defp claim_line(claim), do: "Triage: #{claim["id"]} equivalent (#{claim["reason"]})"

  defp weakening_line(finding) do
    detail = if finding["detail"], do: " (#{finding["detail"]})", else: ""

    "Weakened tests since #{finding["commit"]}: #{finding["kind"]} in #{finding["file"]}" <>
      "#{detail}; cached results of that commit were not reused"
  end

  defp more(%{more: 0}), do: []
  defp more(page), do: ["  #{page.more} more, see --page #{page.page + 1}"]

  defp verdict_lines(summary) do
    advisory = if summary.advisory?, do: " (advisory)", else: ""

    [
      "Verdict: #{summary.verdict}#{advisory} (exit #{summary.exit_code})"
      | Enum.map(summary.failures, &failure_line/1)
    ]
  end

  defp failure_line(%{rule: :incomplete}), do: "  incomplete: mutants were left pending"

  defp failure_line(%{rule: :no_coverage} = failure),
    do: "  no_coverage: #{failure.mutant_id} in #{failure.file}"

  defp failure_line(%{file: nil} = failure),
    do: "  #{failure.rule}: the run scored #{score(failure.score)} < #{failure.threshold}"

  defp failure_line(failure),
    do: "  #{failure.rule}: #{failure.file} scored #{score(failure.score)} < #{failure.threshold}"

  defp location(%Mutant{file: file} = mutant), do: "#{file}:#{Mutant.line(mutant)}"

  defp change(mutant),
    do: "#{mutant.operator}: #{cut(mutant.original)} -> #{cut(mutant.replacement)}"

  defp cut(text) do
    text = text |> String.replace(~r/\s+/, " ") |> String.trim()
    if String.length(text) > @shown, do: String.slice(text, 0, @shown) <> "...", else: text
  end

  defp page(survivors, opts) do
    per_page = Keyword.get(opts, :per_page, 20)
    number = Keyword.get(opts, :page, 1)
    shown = survivors |> Enum.drop((number - 1) * per_page) |> Enum.take(per_page)
    more = max(length(survivors) - number * per_page, 0)
    {shown, %{page: number, per_page: per_page, total: length(survivors), more: more}}
  end

  @doc "The agent document of a finished run (`DESIGN.md` §5.2). Options as `human/2`."
  @spec agent(Run.t(), keyword()) :: Jason.OrderedObject.t()
  def agent(%Run{summary: summary} = run, opts) do
    {shown, page} = run |> survivors(opts) |> page(opts)

    ordered([
      {"format", 1},
      {"kind", "run"},
      {"summary", agent_summary(run, summary, opts)},
      {"survivors", Enum.map(shown, fn {mutant, result} -> mutant(mutant, result) end)},
      {"not_scored", Enum.map(not_scored(run), &not_scored_entry/1)},
      {"page",
       ordered([
         {"page", page.page},
         {"per_page", page.per_page},
         {"total", page.total},
         {"more", page.more},
         {"next", next(page, run)}
       ])}
    ])
  end

  # Every mutant that ran into trouble or did not run, with its reason, so an agent that
  # gets exit 3 (or an incomplete run) sees which mutants and why. Never paged or cut.
  defp not_scored(run) do
    for mutant <- run.mutants,
        result <- [run.results[mutant.id]],
        result != nil and result.status in [:harness_error, :compile_error, :pending],
        do: {mutant, result}
  end

  defp not_scored_entry({mutant, result}) do
    ordered([
      {"id", mutant.id},
      {"status", Atom.to_string(result.status)},
      {"file", mutant.file},
      {"line", Mutant.line(mutant)},
      {"function", Mutant.mfa(mutant)},
      {"operator", Atom.to_string(mutant.operator)},
      {"reason", result.reason}
    ])
  end

  defp next(%{more: 0}, _run), do: nil

  defp next(page, run),
    do:
      "mix juggernaut.survivors --run #{run.id} --page #{page.page + 1} " <>
        "--per-page #{page.per_page} --format agent"

  defp agent_summary(run, summary, opts) do
    ordered([
      {"run_id", run.id},
      {"verdict", Atom.to_string(summary.verdict)},
      {"exit_code", summary.exit_code},
      {"advisory", summary.advisory?},
      {"lane", Atom.to_string(run.lane)},
      {"scope",
       ordered([
         {"kind", Atom.to_string(run.scope.kind)},
         {"ref", run.scope.ref},
         {"files", files(run)}
       ])},
      {"commit", run.commit},
      {"dirty", run.dirty?},
      {"seed", run.seed},
      {"counts", keyed(summary.counts)},
      {"kill_kinds", keyed(summary.kill_kinds)},
      {"score",
       ordered([
         {"run", summary.score.run},
         {"core", summary.score.core},
         {"files", keyed(summary.score.files)}
       ])},
      {"thresholds", thresholds(opts)},
      {"failures", Enum.map(summary.failures, &failure/1)},
      {"new_ignores", summary.new_ignores},
      {"triage_claims", Enum.map(summary.triage_claims, &claim/1)},
      {"weakening", Enum.map(summary.weakening, &weakening/1)},
      {"durations_ms",
       ordered([
         {"wall", summary.wall_ms},
         {"phases", ordered(Enum.map(run.phases, &{Atom.to_string(&1.name), &1.duration_ms}))}
       ])},
      {"reused",
       ordered([
         {"results", summary.reused.results},
         {"recorded_ms", summary.reused.recorded_ms},
         {"basis", "recorded durations of the reused results"}
       ])},
      {"recycles", length(run.recycles)}
    ])
  end

  defp claim(claim),
    do: ordered(for key <- ~w(id core acked state reason by), do: {key, claim[key]})

  defp weakening(finding),
    do: ordered(for key <- ~w(kind file detail commit), do: {key, finding[key]})

  defp thresholds(opts) do
    thresholds = Keyword.get(opts, :thresholds, [])

    ordered([
      {"core", thresholds[:core]},
      {"changed", thresholds[:changed]},
      {"per", thresholds[:per] && Atom.to_string(thresholds[:per])}
    ])
  end

  defp failure(failure) do
    ordered([
      {"rule", Atom.to_string(failure.rule)},
      {"file", failure.file},
      {"mutant_id", failure.mutant_id},
      {"score", failure.score},
      {"threshold", failure.threshold}
    ])
  end

  @doc "One mutant and its result as the agent formats show it."
  @spec mutant(Mutant.t(), Result.t()) :: Jason.OrderedObject.t()
  def mutant(%Mutant{} = mutant, %Result{} = result) do
    {line, column} = mutant.location.start

    ordered([
      {"id", mutant.id},
      {"status", Atom.to_string(result.status)},
      {"kill_kind", result.kill_kind && Atom.to_string(result.kill_kind)},
      {"core", mutant.core?},
      {"file", mutant.file},
      {"line", line},
      {"column", column},
      {"function", Mutant.mfa(mutant)},
      {"operator", Atom.to_string(mutant.operator)},
      {"variant", mutant.variant},
      {"diff", mutant.diff},
      {"selection", Atom.to_string(result.selection)},
      {"reason", result.reason},
      {"killed_by", result.killed_by && result.killed_by.id},
      {"control", result.control && Atom.to_string(result.control)},
      {"tests_ran", Enum.map(result.tests, &test/1)},
      {"duration_ms", result.duration_ms},
      {"verify", "mix juggernaut.check #{MutantId.hash_part(mutant.id)} --format agent"}
    ])
  end

  defp test(ref) do
    ordered([
      {"id", ref.id},
      {"name", Atom.to_string(ref.name)},
      {"ms", ref.duration_ms},
      {"outcome", ref.outcome && Atom.to_string(ref.outcome)}
    ])
  end

  defp keyed(map) do
    map
    |> Enum.map(fn {key, value} -> {to_string(key), value} end)
    |> Enum.sort()
    |> ordered()
  end

  defp ordered(pairs), do: Jason.OrderedObject.new(pairs)
end
