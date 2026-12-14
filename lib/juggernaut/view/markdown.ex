defmodule Juggernaut.View.Markdown do
  @moduledoc """
  The markdown format (`--format markdown`, design notes §5.4), for pull requests, CI step
  summaries and release notes: a summary table, the mutants left unproven per file (when
  there are any), the failed rules, the score of each file, one page of survivors grouped
  by file with their diffs, the mutants killed only by integration tests (when there are
  any), and the measured timings.

  Options: see `Juggernaut.View`.
  """

  alias Juggernaut.Mutant
  alias Juggernaut.Result
  alias Juggernaut.Run
  alias Juggernaut.Summary
  alias Juggernaut.View

  @doc "The markdown document of `run`."
  @spec render(Run.t(), keyword() | View.options()) :: iodata()
  def render(%Run{} = run, opts) do
    opts = View.options!(opts)
    summary = run.summary || %Summary{verdict: nil, exit_code: nil}
    {shown, page} = run |> View.survivors(opts) |> View.page(opts.page, opts.per_page)

    [
      "## Juggernaut mutation run `#{run.id}`\n\n",
      headline(run, summary),
      error(View.harness_error_line(run)),
      warning(View.unmatched_core_line(run, &"`#{&1}`")),
      warning(View.unscored_core_line(run, &"`#{&1}`")),
      warning(View.invalid_line(run, &"`#{&1}`")),
      note(View.limit_line(run)),
      widened(View.widened_line(run, &"`#{&1}`")),
      warning(View.followed_by_name_line(run, &"`#{&1}`")),
      warning(View.index_moved_aside_line(run, &"`#{&1}`")),
      counts_table(summary),
      unproven(View.unproven(run)),
      failures(summary),
      ignores(View.new_ignores(run), summary.new_ignores),
      files(run, summary.score, opts.thresholds),
      survivors(run, shown, page),
      integration_only(View.integration_only(run, opts)),
      timings(run, summary)
    ]
  end

  defp headline(run, summary) do
    verdict =
      if summary.verdict,
        do: "**Verdict: #{summary.verdict}** (exit #{summary.exit_code})",
        else: "**No verdict**"

    advisory = if summary.advisory?, do: " (advisory)", else: ""

    commit =
      if run.commit,
        do: " · commit `#{run.commit}`" <> if(run.dirty?, do: " (dirty)", else: ""),
        else: ""

    "#{verdict} · #{run.lane} lane#{advisory} · #{escape(View.scope(run))}#{commit}\n\n"
  end

  defp error(nil), do: []
  defp error(line), do: ["**Error:** ", escape(line), "\n\n"]

  # The patterns are in code spans, which escaping would break; the rest is plain words.
  defp warning(nil), do: []
  defp warning(line), do: ["**Warning:** ", line, "\n\n"]

  defp note(nil), do: []
  defp note(line), do: ["**Note:** ", line, "\n\n"]

  # What widened the changed scope (HOL-212): a warning when nothing could be added.
  defp widened({:widened, line}), do: ["**Widened:** ", line, "\n\n"]
  defp widened({:warning, line}), do: warning(line)
  defp widened(nil), do: []

  @columns [
    {"Mutants", :mutants},
    {"Killed", :killed},
    {"Survived", :survived},
    {"No coverage", :no_coverage},
    {"Unproven", :unproven},
    {"Timeouts", :timeout},
    {"Ignored", :ignored},
    {"Pending", :pending},
    {"Reused", :reused}
  ]

  defp counts_table(summary) do
    heads = Enum.map(@columns, &elem(&1, 0)) ++ ["Score", "Core"]
    cells = Enum.map(@columns, fn {_, key} -> Map.get(summary.counts, key, 0) end)
    cells = cells ++ [View.percent(summary.score[:run]), View.percent(summary.score[:core])]
    [table(heads, [cells]), ?\n]
  end

  # Mutants not decided, whatever the reason: not in the table's columns, so counted per
  # file here, core files first.
  defp unproven([]), do: []

  defp unproven(files) do
    total = files |> Enum.map(& &1.count) |> Enum.sum()

    listed =
      Enum.map_join(files, ", ", fn file ->
        "`#{file.file}` #{file.count}" <> if(file.core?, do: " (core)", else: "")
      end)

    [
      "**Unproven: #{total}**, not scored, not decided: ",
      listed,
      "

"
    ]
  end

  # HOL-597: each comment a change added to stop testing something, for its reviewer.
  defp ignores({:new, line}, ignores) do
    items =
      for ignore <- ignores do
        {place, comment, reason} = View.new_ignore(ignore)
        reason = if reason == "", do: "", else: [" ", escape(reason)]
        ["- `", place, "` `", comment, "`", reason, ?\n]
      end

    ["### Ignore comments ", escape(line), "\n\n", items, ?\n]
  end

  defp ignores({_none_or_not_compared, line}, _ignores),
    do: ["**Ignore comments:** ", escape(line), "\n\n"]

  defp ignores(nil, _ignores), do: []

  defp failures(%Summary{failures: []}), do: []

  defp failures(summary) do
    items = Enum.map(summary.failures, &["- ", failure(&1, summary.counts), ?\n])
    ["### Failed rules\n\n", items, ?\n]
  end

  defp failure(%{rule: :incomplete, threshold: threshold} = failure, _counts)
       when is_number(threshold) do
    "incomplete: #{subject(failure)} would score #{View.percent(failure[:score])} " <>
      "if its mutants left unproven by deaths by signal or unrepeated timeout kills had survived, threshold #{threshold}"
  end

  defp failure(%{rule: :incomplete}, counts),
    do: "incomplete: #{View.count(Map.get(counts, :pending, 0), "mutant", "mutants")} not run"

  defp failure(%{rule: :no_coverage} = failure, _counts),
    do: "no_coverage: #{subject(failure)} has no covering test"

  defp failure(%{rule: :empty, file: nil}, _counts), do: "empty: the run scored no mutant"

  defp failure(%{rule: :empty} = failure, _counts),
    do: "empty: #{subject(failure)} is core and scored no mutant"

  defp failure(%{rule: :base}, _counts),
    do: "base: the base is HEAD, so the changed scope compared HEAD with itself"

  defp failure(%{rule: :unproven} = failure, _counts),
    do:
      "unproven: #{subject(failure)} has core mutants the build left unproven, so no test was shown to catch the code they change"

  defp failure(failure, _counts) do
    "#{failure.rule}: #{subject(failure)} scored #{View.percent(failure[:score])}, threshold #{failure[:threshold]}"
  end

  defp subject(failure) do
    case failure[:mutant_id] || failure[:file] do
      nil -> "the run"
      name -> "`#{name}`"
    end
  end

  defp files(run, score, thresholds) do
    case score |> Map.get(:files, %{}) |> Enum.sort() do
      [] ->
        []

      files ->
        [
          "### Files\n\n",
          table(["File", "Score", "Threshold", ""], file_rows(run, files, thresholds)),
          ?\n
        ]
    end
  end

  defp file_rows(run, files, thresholds) do
    core = View.core_files(run)

    Enum.map(files, fn {file, file_score} ->
      core? = MapSet.member?(core, file)
      threshold = if core?, do: thresholds[:core], else: thresholds[:changed]
      ["`#{file}`", View.percent(file_score), threshold, if(core?, do: "core", else: "")]
    end)
  end

  defp survivors(_run, _shown, %{total: 0}), do: []

  defp survivors(run, shown, page) do
    first = (page.page - 1) * page.per_page + 1

    range =
      if shown == [],
        do: "none on page #{page.page}",
        else: "#{first}-#{first + length(shown) - 1}"

    groups =
      shown
      |> Enum.chunk_by(fn {mutant, _, _} -> mutant.file end)
      |> Enum.map(&group/1)

    ["### Survivors (#{range} of #{page.total})\n\n", groups, more(run, page)]
  end

  defp group([{%Mutant{file: file}, _, _} | _] = survivors) do
    ["#### `#{file}`\n\n", Enum.map(survivors, &survivor/1)]
  end

  @doc "One survivor as a markdown list item with its diff fence (also used by `mix juggernaut.survivors`)."
  @spec survivor(View.survivor()) :: iodata()
  def survivor({mutant, result, status}) do
    {line, _column} = mutant.location.start
    core = if mutant.core?, do: " (core)", else: ""
    fence = fence(mutant.diff)

    [
      "- **#{status}**#{core} `#{mutant.id}` line #{line}, `#{family(mutant)}` in `#{Mutant.mfa(mutant)}`\n",
      "  - #{tests(result)}\n",
      "  - verify: `#{View.verify_command(mutant.id, nil)}`\n\n",
      "  #{fence}diff\n",
      mutant.diff |> String.split("\n", trim: true) |> Enum.map(&["  ", &1, ?\n]),
      "  #{fence}\n\n"
    ]
  end

  defp family(%Mutant{operator: operator, variant: nil}), do: "#{operator}"
  defp family(%Mutant{operator: operator, variant: variant}), do: "#{operator}:#{variant}"

  defp tests(%Result{tests: []}), do: "no test executes this code"

  defp tests(%Result{tests: tests} = result) do
    ran = Enum.map_join(tests, ", ", &"`#{&1.id}`")

    miss =
      case result.nearest_miss do
        nil ->
          ""

        %{test: test, site_hits: hits} ->
          "; nearest miss `#{test}` (#{View.count(hits, "hit", "hits")})"
      end

    "tests ran: #{ran}#{miss}"
  end

  defp integration_only([]), do: []

  defp integration_only(listed) do
    rows =
      Enum.map(listed, fn {mutant, result} ->
        core = if mutant.core?, do: " (core)", else: ""
        killer = if result.killed_by, do: "`#{result.killed_by.id}`", else: "-"
        ["`#{mutant.id}`#{core}", "`#{mutant.file}:#{Mutant.line(mutant)}`", killer]
      end)

    [
      "### Killed only by integration tests (#{length(listed)})\n\n",
      "Counted as killed; every unit test of these mutants passed with the mutant on.\n\n",
      table(["Mutant", "Location", "Killed by"], rows),
      ?\n
    ]
  end

  defp more(_run, %{more: 0}), do: []

  defp more(run, page) do
    "_#{page.more} more, see `#{View.next_page_command(run.id, page, :markdown)}`._\n\n"
  end

  defp timings(run, summary) do
    rows =
      Enum.map(View.phases(run), fn {name, ms} -> [name, ms] end) ++
        [["**wall**", summary.wall_ms]]

    reused =
      case View.reused(summary.reused) do
        nil -> []
        text -> [text, ".\n"]
      end

    ["### Timings (measured, ms)\n\n", table(["Phase", "ms"], rows), ?\n, reused]
  end

  defp table(heads, rows) do
    [
      row(heads),
      row(Enum.map(heads, fn _ -> "---" end)),
      Enum.map(rows, &row/1)
    ]
  end

  defp row(cells), do: ["| ", Enum.map_join(cells, " | ", &cell/1), " |\n"]

  defp cell(value), do: value |> to_string() |> String.replace("|", "\\|")

  # A code fence longer than any backtick run in the text, so a diff holding ``` is safe.
  defp fence(text) do
    longest =
      ~r/`+/
      |> Regex.scan(text)
      |> Enum.map(fn [run] -> String.length(run) end)
      |> Enum.max(fn -> 0 end)

    String.duplicate("`", max(3, longest + 1))
  end

  defp escape(text), do: String.replace(text, ~r/([\\`*_\[\]<>|])/, "\\\\\\1")
end
