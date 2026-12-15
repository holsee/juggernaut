defmodule Juggernaut.Report.Data do
  @moduledoc """
  The data document the HTML dashboard embeds (`mix juggernaut.report`, design notes §11).

  Every figure is taken from, or counted from, what was recorded: the selected run (its
  mutants, results, phases and summary), the run before it (to tell new survivors from
  ones already there) and the history records (trends and phase clocks over runs). The
  page's script only lays these figures out; it computes nothing that is shown as a
  number except formatting. Each section names its basis: `measured` (by the selected
  run), `recorded` (by the run a reused result came from, or by earlier runs in the
  history) or `counted` (from the recorded statuses). Nothing is estimated.

  The document is `%{format: 1, kind: "report", ...}`; `Juggernaut.Report.Html` encodes it.

  Each test a mutant ran is written once, in `test_refs` (sorted by id, then name): a
  mutant's `tests` and `killed_by` are `[index, duration_ms, outcome]` into it. A run whose
  suite selections each ran hundreds of tests otherwise repeats every name and file
  once per mutant (a large Phoenix app's 2067-mutant run made a 39.5 MB page). A test is keyed by its
  id and its name together: an id is only `file:line`, so tests a loop defines share one.
  """

  alias Juggernaut.Mutant
  alias Juggernaut.Report.CodeMap
  alias Juggernaut.Report.Overview
  alias Juggernaut.Report.Tests
  alias Juggernaut.Report.Trends
  alias Juggernaut.Result
  alias Juggernaut.Run
  alias Juggernaut.View
  alias Juggernaut.View.Profile

  @typedoc """
  What the document is built from: the run shown, the run recorded before it (or `nil`),
  the history records (oldest first, already limited) and the view options (thresholds,
  timeouts, sources).
  """
  @type inputs :: %{
          run: Run.t(),
          previous: Run.t() | nil,
          history: [map()],
          options: View.options()
        }

  @doc "The data document for `inputs`."
  @spec build(inputs()) :: map()
  def build(%{run: %Run{} = run, options: options} = inputs) do
    new_keys = Overview.new_survivor_keys(run, inputs.previous, options)
    refs = test_refs(run)
    index = refs |> Enum.with_index() |> Map.new(fn {ref, i} -> {{ref.id, ref.name}, i} end)

    %{
      format: 1,
      kind: "report",
      juggernaut: Juggernaut.version(),
      run: run_info(run),
      previous: inputs.previous && inputs.previous.id,
      overview: Overview.build(run, new_keys, options),
      files: CodeMap.build(run, options),
      selections: Map.new(Result.selections(), &{&1, View.selection_text(&1)}),
      test_refs: refs,
      mutants: Enum.map(run.mutants, &mutant(run, &1, new_keys, options, index)),
      sources: sources(run, options.sources),
      tests: Tests.build(run),
      performance: performance(run, inputs.history),
      trends: Trends.runs(inputs.history, run.id)
    }
    |> unfinished(options.unfinished_run, run)
  end

  # A later run that left no record, with the sentence the page shows on top; the key only
  # then, as in the agent documents.
  defp unfinished(data, nil, _run), do: data

  defp unfinished(data, unfinished, run),
    do:
      Map.put(
        data,
        :unfinished_run,
        Map.put(unfinished, :message, View.Unfinished.message(unfinished, run.id))
      )

  defp run_info(run) do
    %{
      id: run.id,
      started_at: DateTime.to_iso8601(run.started_at),
      finished_at: run.finished_at && DateTime.to_iso8601(run.finished_at),
      actor: run.actor,
      lane: run.lane,
      scope: View.scope(run),
      commit: run.commit,
      dirty: run.dirty?,
      workers: run.workers,
      seed: run.seed,
      version: run.version,
      elixir: run.elixir,
      otp: run.otp,
      argv: run.argv
    }
  end

  @doc """
  One mutant as the inspector shows it. `shown` is how the survivor list shows it
  (`survived`, `no_coverage`, `timeout` when timeouts are scored as survived) or the
  recorded status; `new` is `true` for a survivor the previous run did not have, `false`
  for one it had, and `nil` when it is not a survivor or there is no previous run.
  `index` maps a test, as `{id, name}` with the name a string, to its place in the
  document's `test_refs`.
  """
  @spec mutant(
          Run.t(),
          Mutant.t(),
          MapSet.t() | nil,
          View.options(),
          %{{String.t(), String.t()} => integer()}
        ) :: map()
  def mutant(run, %Mutant{} = m, new_keys, options, index) do
    result = View.result(run, m)
    shown = View.survivor_status(result, options.timeouts)
    {line, column} = m.location.start
    {end_line, end_column} = m.location.end

    %{
      id: m.id,
      hash: View.hash(m.id),
      file: m.file,
      line: line,
      column: column,
      end_line: end_line,
      end_column: end_column,
      function: Mutant.mfa(m),
      operator: m.operator,
      family: View.family(m),
      category: m.category,
      position: m.position,
      core: m.core?,
      original: m.original,
      replacement: m.replacement,
      diff: m.diff,
      ignore: m.ignore && Map.take(m.ignore, [:prefix, :scope, :filter, :reason, :line]),
      status: result.status,
      shown: shown || result.status,
      survivor: not is_nil(shown),
      new: new?(shown, new_keys, m.key),
      kill_kind: result.kill_kind,
      test_lane: result.test_lane,
      selection: result.selection,
      tests: Enum.map(result.tests, &ran(&1, index)),
      killed_by: result.killed_by && ran(result.killed_by, index),
      nearest_miss: result.nearest_miss,
      duration_ms: result.duration_ms,
      worker: result.worker,
      reused_from: result.reused_from,
      control: result.control,
      reason: result.reason,
      origin: result.origin,
      verify: View.verify_command(m.id, nil)
    }
  end

  defp new?(nil, _new_keys, _key), do: nil
  defp new?(_shown, nil, _key), do: nil
  defp new?(_shown, new_keys, key), do: MapSet.member?(new_keys, key)

  # Every test the run's mutants ran or were killed by, once each, sorted by id then name.
  # Same-line tests (a `for` loop of `test`) share an id, so the name is part of the key.
  defp test_refs(run) do
    run.results
    |> Map.values()
    |> Enum.flat_map(&[&1.killed_by | &1.tests])
    |> Enum.reject(&is_nil/1)
    |> Enum.map(&(&1 |> test_ref() |> Map.take([:id, :name, :file, :line])))
    |> Enum.uniq_by(&{&1.id, &1.name})
    |> Enum.sort_by(&{&1.id, &1.name})
  end

  # One test as a mutant ran it: its place in `test_refs`, its time and its outcome.
  defp ran(test, index),
    do: [Map.fetch!(index, {test.id, Atom.to_string(test.name)}), test.duration_ms, test.outcome]

  @doc "A test reference as the page shows it."
  @spec test_ref(Juggernaut.TestRef.t()) :: map()
  def test_ref(test) do
    %{
      id: test.id,
      name: Atom.to_string(test.name),
      file: test.file,
      line: test.line,
      duration_ms: test.duration_ms,
      outcome: test.outcome
    }
  end

  defp sources(run, sources) do
    run.mutants |> Enum.map(& &1.file) |> Enum.uniq() |> Map.new(&{&1, Map.get(sources, &1)})
  end

  defp performance(run, history) do
    profile = Profile.profile(run)

    %{
      basis: "measured by this run; reused results only under reused, with their recorded time",
      wall_ms: profile.wall_ms,
      phases: Enum.map(profile.phases, fn {name, ms} -> %{name: name, ms: ms} end),
      selection: profile.selection,
      fallbacks: profile.fallbacks,
      workers: profile.workers,
      recycles: profile.recycles,
      reused: Map.put(profile.reused, :basis, "recorded durations of the reused results"),
      misses: profile.misses,
      boot_set: profile.boot_set,
      statuses: Enum.frequencies_by(run.mutants, &View.result(run, &1).status),
      jobs: Enum.count(run.mutants, &job?(View.result(run, &1))),
      phase_history: Trends.phases(history)
    }
  end

  @doc "Whether a result ran a job in its run: a selection other than none, not reused."
  @spec job?(Result.t()) :: boolean()
  def job?(%Result{selection: selection, reused_from: reused}),
    do: selection != :none and is_nil(reused)
end
