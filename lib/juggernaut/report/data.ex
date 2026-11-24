defmodule Juggernaut.Report.Data do
  @moduledoc """
  The data document the HTML dashboard embeds (`mix juggernaut.report`, `DESIGN.md` §11).

  Every figure is taken from, or counted from, what was recorded: the selected run (its
  mutants, results, phases and summary), the run before it (to tell new survivors from
  ones already there) and the history records (trends and phase clocks over runs). The
  page's script only lays these figures out; it computes nothing that is shown as a
  number except formatting. Each section names its basis: `measured` (by the selected
  run), `recorded` (by the run a reused result came from, or by earlier runs in the
  history) or `counted` (from the recorded statuses). Nothing is estimated.

  The document is `%{format: 1, kind: "report", ...}`; `Juggernaut.Report.Html` encodes it.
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

    %{
      format: 1,
      kind: "report",
      juggernaut: Juggernaut.version(),
      run: run_info(run),
      previous: inputs.previous && inputs.previous.id,
      overview: Overview.build(run, new_keys, options),
      files: CodeMap.build(run, options),
      selections: Map.new(Result.selections(), &{&1, View.selection_text(&1)}),
      mutants: Enum.map(run.mutants, &mutant(run, &1, new_keys, options)),
      sources: sources(run, options.sources),
      tests: Tests.build(run),
      performance: performance(run, inputs.history),
      trends: Trends.runs(inputs.history, run.id)
    }
  end

  defp run_info(run) do
    %{
      id: run.id,
      started_at: run.started_at && DateTime.to_iso8601(run.started_at),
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
  """
  @spec mutant(Run.t(), Mutant.t(), MapSet.t() | nil, View.options()) :: map()
  def mutant(run, %Mutant{} = m, new_keys, options) do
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
      selection: result.selection,
      tests: Enum.map(result.tests, &test_ref/1),
      killed_by: result.killed_by && test_ref(result.killed_by),
      nearest_miss: result.nearest_miss,
      duration_ms: result.duration_ms,
      worker: result.worker,
      reused_from: result.reused_from,
      control: result.control,
      reason: result.reason,
      verify: View.verify_command(m.id, nil)
    }
  end

  defp new?(nil, _new_keys, _key), do: nil
  defp new?(_shown, nil, _key), do: nil
  defp new?(_shown, new_keys, key), do: MapSet.member?(new_keys, key)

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
