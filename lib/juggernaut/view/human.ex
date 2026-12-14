defmodule Juggernaut.View.Human do
  @moduledoc """
  The human format (design notes §5.1): survivors, each with its diff, the tests that ran
  and how to re-check it, then a summary with the counts, scores against the thresholds,
  an `Unproven` row
  counting the mutants not decided per file (`Juggernaut.View.unproven/1`), when there are
  any, the measured phase times, the recorded time of reused results, new ignores, triage
  claims and the gate verdict with the rules that failed. A `Lanes` row names the mutants
  killed only by integration tests (`Juggernaut.View.integration_only/2`), when there are
  any.

  `render/2` shows a finished run; `Juggernaut.View.Live` shows a run as it goes and uses
  `survivor/4` and `summary/2` from here. Colour is used only with the `ansi` option, so
  output to a file or a pipe has no control sequences.

  Options: see `Juggernaut.View`.
  """

  alias Juggernaut.Cache
  alias Juggernaut.Mutant
  alias Juggernaut.Result
  alias Juggernaut.Run
  alias Juggernaut.Summary
  alias Juggernaut.TestRef
  alias Juggernaut.View

  @label_width 10

  @doc "A finished run: one page of survivors, then the summary."
  @spec render(Run.t(), keyword() | View.options()) :: iodata()
  def render(%Run{} = run, opts) do
    opts = View.options!(opts)
    {shown, page} = run |> View.survivors(opts) |> View.page(opts.page, opts.per_page)
    [survivors(run, shown, page, opts), summary(run, opts)]
  end

  defp survivors(_run, [], %{total: 0}, _opts), do: []

  defp survivors(run, shown, page, opts) do
    blocks =
      Enum.map(shown, fn {mutant, result, status} ->
        [survivor(mutant, result, status, opts), ?\n]
      end)

    [
      format([:bright, "Survivors (#{page.total})", :reset, "\n\n"], opts),
      blocks,
      past_end(run, shown, page),
      more(run, page)
    ]
  end

  # A page past the last one names the last page rather than show an empty list.
  defp past_end(run, [], page) do
    last = View.last_page(page)

    "Page #{page.page} is past the end: #{View.count(page.total, "survivor", "survivors")} fill " <>
      "#{View.count(last, "page", "pages")} of #{page.per_page}, " <>
      "the last is --page #{last} (#{View.page_command(run.id, last, page.per_page, nil)})\n\n"
  end

  defp past_end(_run, _shown, _page), do: []

  defp more(_run, %{more: 0}), do: []

  defp more(run, page) do
    "#{page.more} more, see --page #{page.page + 1} (#{View.next_page_command(run.id, page, nil)})\n\n"
  end

  @doc "One survivor: what changed, where, the tests that ran and how to re-check it."
  @spec survivor(Mutant.t(), Result.t(), View.survivor_status(), keyword() | View.options()) ::
          iodata()
  def survivor(%Mutant{} = mutant, %Result{} = result, status, opts) do
    opts = View.options!(opts)
    {line, column} = mutant.location.start

    format(
      [
        label(status),
        "  ",
        :bright,
        mutant.id,
        :reset,
        if(mutant.core?, do: [:magenta, "  core", :reset], else: []),
        "\n  #{mutant.file}:#{line}:#{column} in #{Mutant.mfa(mutant)} (#{family(mutant)})\n",
        diff(mutant.diff),
        tests(result.tests),
        nearest_miss(result.nearest_miss),
        "  verify: #{View.verify_command(mutant.id, nil)}\n"
      ],
      opts
    )
  end

  defp label(:survived), do: [:red, :bright, "SURVIVED", :reset]
  defp label(:no_coverage), do: [:yellow, :bright, "NO COVERAGE", :reset]
  defp label(:timeout), do: [:red, :bright, "TIMEOUT (scored as survived)", :reset]

  defp family(%Mutant{operator: operator, variant: nil}), do: "#{operator}"
  defp family(%Mutant{operator: operator, variant: variant}), do: "#{operator}:#{variant}"

  defp diff(diff) do
    diff
    |> String.split("\n", trim: true)
    |> Enum.map(&["    ", diff_colour(&1), &1, :reset, "\n"])
  end

  defp diff_colour("@@" <> _), do: :cyan
  defp diff_colour("-" <> _), do: :red
  defp diff_colour("+" <> _), do: :green
  defp diff_colour(_line), do: :reset

  defp tests([]), do: "  tests ran: none (no test executes this code)\n"

  defp tests(tests) do
    passed = Enum.count(tests, &(&1.outcome == :passed))

    heading =
      if passed == length(tests),
        do: "  tests ran: #{length(tests)}, all passed\n",
        else: "  tests ran: #{length(tests)}, #{passed} passed\n"

    [heading | Enum.map(tests, &test_line/1)]
  end

  defp test_line(%TestRef{} = test) do
    ms = if test.duration_ms, do: "  " <> View.duration(test.duration_ms), else: ""
    "    #{test.id}  #{test.name}#{ms}\n"
  end

  defp nearest_miss(nil), do: []

  defp nearest_miss(%{test: test, site_hits: hits}),
    do: "  nearest miss: #{test} (ran the mutated code #{View.count(hits, "time", "times")})\n"

  @doc """
  The run summary: what ran, the counts, the scores, measured timings, reused results
  (labelled as recorded, never measured), ignores, triage claims and the verdict.
  """
  @spec summary(Run.t(), keyword() | View.options()) :: iodata()
  def summary(%Run{} = run, opts) do
    opts = View.options!(opts)
    summary = run.summary || %Summary{verdict: nil, exit_code: nil}

    format(
      [
        header(run, summary),
        row("Mutants", counts(summary.counts)),
        row("Unproven", unproven(View.unproven(run))),
        row("Kills", kills(summary.kill_kinds)),
        row("Deaths", deaths(summary.signal_deaths)),
        row("Lanes", integration_only(View.integration_only(run, opts))),
        row("Score", score(summary.score, opts.thresholds)),
        files(run, summary.score),
        row("Timings", timings(run, summary)),
        row("Reused", reused(summary.reused)),
        row("Cache", cache(summary)),
        row("Ignores", ignores(summary.new_ignores)),
        row("Triage", triage(summary.triage_claims)),
        row("Weakened", weakening(summary.weakening)),
        row("Error", View.harness_error_line(run)),
        row("Warning", View.unmatched_core_line(run)),
        row("Warning", View.unscored_core_line(run)),
        row("Warning", View.invalid_line(run)),
        row("Note", View.limit_line(run)),
        widened_row(View.widened_line(run)),
        row("Warning", View.followed_by_name_line(run)),
        row("Warning", View.index_moved_aside_line(run)),
        verdict(summary)
      ],
      opts
    )
  end

  defp widened_row({:widened, line}), do: row("Widened", line)
  defp widened_row({:warning, line}), do: row("Warning", line)
  defp widened_row(nil), do: []

  defp header(run, summary) do
    parts =
      [
        "run #{run.id}",
        "#{run.lane} lane" <> if(summary.advisory?, do: " (advisory)", else: ""),
        View.scope(run),
        commit(run),
        run.actor && "by #{run.actor}"
      ]
      |> Enum.reject(&is_nil/1)

    [:bright, Enum.join(parts, " · "), :reset, "\n"]
  end

  defp commit(%Run{commit: nil}), do: nil
  defp commit(%Run{commit: commit, dirty?: true}), do: "commit #{commit} (dirty)"
  defp commit(%Run{commit: commit}), do: "commit #{commit}"

  defp row(_label, nil), do: []
  defp row(label, text), do: [String.pad_trailing(label, @label_width), text, "\n"]

  @count_labels [
    killed: "killed",
    survived: "survived",
    no_coverage: "no coverage",
    ignored: "ignored",
    equivalent: "equivalent",
    compile_error: "compile error",
    unproven: "unproven",
    harness_error: "harness error",
    pending: "pending"
  ]

  defp counts(counts) do
    listed =
      for {key, label} <- @count_labels,
          n = Map.get(counts, key, 0),
          n > 0 or key in [:killed, :survived, :unproven],
          do: "#{n} #{label}"

    "#{Map.get(counts, :mutants, 0)}: " <> Enum.join(listed, ", ")
  end

  # Mutants not decided, whatever the reason: counted per file, core files first, so code
  # that was never tested does not pass unseen.
  defp unproven([]), do: nil

  defp unproven(files) do
    total = files |> Enum.map(& &1.count) |> Enum.sum()

    "#{total}, not scored: " <>
      Enum.map_join(files, ", ", fn file ->
        "#{file.file} #{file.count}" <> if(file.core?, do: " (core)", else: "")
      end)
  end

  defp kills(kill_kinds) do
    case for(
           kind <- Result.kill_kinds(),
           n = Map.get(kill_kinds, kind, 0),
           n > 0,
           do: "#{n} #{kind}"
         ) do
      [] -> nil
      listed -> Enum.join(listed, ", ")
    end
  end

  # The kills only an integration test made (every unit test passed first): killed for the
  # gate, named here so the unit tests they slipped past can be strengthened.
  defp integration_only([]), do: nil

  defp integration_only(listed) do
    "#{View.count(length(listed), "mutant", "mutants")} killed only by integration tests " <>
      "(every unit test passed): " <> Enum.map_join(listed, ", ", fn {mutant, _} -> mutant.id end)
  end

  defp score(score, thresholds) do
    "run #{View.percent(score[:run])} · core #{View.percent(score[:core])} " <>
      "(threshold #{thresholds[:core]}) · changed threshold #{thresholds[:changed]} per #{thresholds[:per]}"
  end

  defp files(run, score) do
    files = score |> Map.get(:files, %{}) |> Enum.sort()
    core = View.core_files(run)
    width = files |> Enum.map(&String.length(elem(&1, 0))) |> Enum.max(fn -> 0 end)

    Enum.map(files, fn {file, file_score} ->
      tag = if MapSet.member?(core, file), do: [:magenta, "  core", :reset], else: []

      [
        String.duplicate(" ", @label_width + 2),
        String.pad_trailing(file, width),
        "  ",
        String.pad_leading(View.percent(file_score), 6),
        tag,
        "\n"
      ]
    end)
  end

  defp timings(run, summary) do
    phases =
      Enum.map_join(View.phases(run), " · ", fn {name, ms} -> "#{name} #{View.duration(ms)}" end)

    "wall #{View.duration(summary.wall_ms)} (measured)" <>
      if(phases == "", do: "", else: ": " <> phases)
  end

  defp reused(reused) do
    case View.reused(reused) do
      nil -> nil
      "Reused " <> text -> text
    end
  end

  # Why the cache did not answer, and what the run wrote to it.
  defp cache(summary) do
    miss = Map.get(summary.reused, :miss)

    [missed(miss), written(summary.cache_written)]
    |> Enum.reject(&is_nil/1)
    |> case do
      [] -> nil
      parts -> Enum.join(parts, " · ")
    end
  end

  defp missed(nil), do: nil

  defp missed(%{globals: globals, mutants: mutants, unkeyed: unkeyed}) do
    counts =
      for reason <- Cache.misses(), n = mutants[reason], n, do: "#{n} #{reason}"

    [
      globals && "nothing reused: " <> globals,
      counts != [] && "missed: " <> Enum.join(counts, ", "),
      unkeyed != [] && "path dependencies in no key: " <> Enum.join(unkeyed, ", ")
    ]
    |> Enum.filter(&is_binary/1)
    |> case do
      [] -> nil
      parts -> Enum.join(parts, "; ")
    end
  end

  defp written(nil), do: nil
  defp written(%{written: true, entries: n}), do: "wrote #{View.count(n, "result", "results")}"
  defp written(%{reason: reason}), do: "wrote nothing: " <> reason

  # The worker deaths by a signal while a mutant was on, by signal, most first.
  defp deaths(deaths) when map_size(deaths) == 0, do: nil

  defp deaths(deaths) do
    by_signal =
      deaths
      |> Enum.sort_by(fn {signal, n} -> {-n, signal} end)
      |> Enum.map_join(", ", fn {signal, n} -> "#{n} #{signal}" end)

    "#{deaths |> Map.values() |> Enum.sum()} by signal with a mutant on (#{by_signal}); " <>
      "each mutant was tried once more on a fresh worker"
  end

  defp ignores([]), do: nil

  defp ignores(ignores) do
    "new: " <>
      Enum.map_join(ignores, "; ", fn ignore ->
        "#{ignore["file"]}:#{ignore["line"]} #{ignore["prefix"]}" <>
          filter(ignore["filter"]) <> reason(ignore["reason"])
      end)
  end

  defp filter(nil), do: ""
  defp filter([]), do: ""
  defp filter(filter), do: "[#{Enum.join(filter, ",")}]"

  defp reason(nil), do: ""
  defp reason(reason), do: " " <> reason

  defp triage([]), do: nil

  defp triage(claims), do: Enum.map_join(claims, "; ", &claim/1)

  defp claim(%{"state" => "unacked"} = claim),
    do: "#{claim["id"]} claimed equivalent, not applied: core, needs a human's --ack"

  defp claim(%{"state" => "lapsed"} = claim),
    do: "#{claim["id"]} claim lapsed (its function changed); the mutant ran"

  defp claim(claim) do
    ack = if claim["core"], do: if(claim["acked"], do: ", acknowledged", else: ""), else: ""
    "#{claim["id"]} equivalent (#{claim["reason"]})#{ack}"
  end

  defp weakening([]), do: nil

  defp weakening(findings) do
    Enum.map_join(findings, "; ", fn finding ->
      detail = if finding["detail"], do: " (#{finding["detail"]})", else: ""

      "#{finding["kind"]} in #{finding["file"]}#{detail} since #{finding["commit"]}, " <>
        "so cached results of that commit were not reused"
    end)
  end

  defp verdict(%Summary{verdict: nil}), do: row("Verdict", "none (the run did not finish)")

  defp verdict(summary) do
    [
      String.pad_trailing("Verdict", @label_width),
      verdict_colour(summary.verdict),
      :bright,
      summary.verdict |> Atom.to_string() |> String.upcase(),
      :reset,
      "  exit #{summary.exit_code}\n",
      Enum.map(summary.failures, &["  - ", failure(&1, summary.counts), "\n"])
    ]
  end

  defp verdict_colour(:pass), do: :green
  defp verdict_colour(:incomplete), do: :yellow
  defp verdict_colour(_verdict), do: :red

  defp failure(%{rule: :incomplete, threshold: threshold} = failure, _counts)
       when is_number(threshold) do
    "incomplete: #{failure[:file] || "the run"} would score #{View.percent(failure[:score])} " <>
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
    "#{failure.rule}: #{subject(failure)} scored #{View.percent(failure[:score])}, " <>
      "threshold #{failure[:threshold]}"
  end

  defp subject(failure), do: failure[:mutant_id] || failure[:file] || "the run"

  defp format(chardata, opts), do: IO.ANSI.format(chardata, opts.ansi)
end
