defmodule Juggernaut.Report.Overview do
  @moduledoc """
  The overview page's data (`DESIGN.md` §11): the recorded verdict, each gate rule with
  the recorded score it was judged on and whether the run's recorded failures name it,
  the counts and kill kinds, the survivors with the new ones first, new ignores, triage
  claims, reuse and the wall time.

  A rule is shown as failed exactly when the run's summary lists a failure for it; the
  page never re-judges the gate.
  """

  alias Juggernaut.Mutant
  alias Juggernaut.Run
  alias Juggernaut.View

  @doc """
  The keys of `run`'s survivors that `previous` did not list as survivors, or `nil` when
  there is no previous run to compare with. Mutants pair by canonical key.
  """
  @spec new_survivor_keys(Run.t(), Run.t() | nil, View.options()) :: MapSet.t() | nil
  def new_survivor_keys(_run, nil, _options), do: nil

  def new_survivor_keys(run, previous, options) do
    MapSet.difference(survivor_keys(run, options), survivor_keys(previous, options))
  end

  defp survivor_keys(run, options) do
    run |> View.survivors(options) |> MapSet.new(fn {mutant, _r, _s} -> mutant.key end)
  end

  @doc "The overview of `run`; `new_keys` from `new_survivor_keys/3`."
  @spec build(Run.t(), MapSet.t() | nil, View.options()) :: map()
  def build(%Run{summary: summary} = run, new_keys, options) do
    Map.merge(summary_fields(summary), %{
      thresholds: Map.new(options.thresholds),
      timeouts: options.timeouts,
      rules: rules(run, options.thresholds),
      survivors: survivors(run, new_keys, options),
      compared: not is_nil(new_keys)
    })
  end

  defp summary_fields(nil) do
    %{
      verdict: nil,
      exit_code: nil,
      advisory: false,
      counts: %{},
      kill_kinds: [],
      score: %{run: nil, core: nil},
      failures: [],
      new_ignores: [],
      triage_claims: [],
      reused: %{results: 0, recorded_ms: 0},
      wall_ms: nil
    }
  end

  defp summary_fields(summary) do
    %{
      verdict: summary.verdict,
      exit_code: summary.exit_code,
      advisory: summary.advisory?,
      counts: summary.counts,
      kill_kinds: kill_kinds(summary.kill_kinds),
      score: Map.take(summary.score, [:run, :core]),
      failures: summary.failures,
      new_ignores: summary.new_ignores,
      triage_claims: summary.triage_claims,
      reused: summary.reused,
      wall_ms: summary.wall_ms
    }
  end

  @doc "Kill kind counts as `[%{kind, count}]` in `Juggernaut.Result.kill_kinds/0` order."
  @spec kill_kinds(map()) :: [%{kind: atom(), count: non_neg_integer()}]
  def kill_kinds(counts) do
    for kind <- Juggernaut.Result.kill_kinds(), do: %{kind: kind, count: Map.get(counts, kind, 0)}
  end

  @doc """
  The gate rules of `run`: the core rule (when the run has core mutants), the changed
  rule per file (non-core files) or for the run, and every `no_coverage` and `incomplete`
  failure. Each has the recorded score and threshold and `passed`.
  """
  @spec rules(Run.t(), keyword()) :: [map()]
  def rules(%Run{summary: nil}, _thresholds), do: []

  def rules(%Run{summary: summary} = run, thresholds) do
    core_files = View.core_files(run)
    failures = summary.failures

    core_rule(core_files, summary, thresholds, failures) ++
      changed_rules(thresholds[:per], core_files, summary, thresholds, failures) ++
      other_failures(failures, summary.counts)
  end

  defp core_rule(core_files, summary, thresholds, failures) do
    if Enum.empty?(core_files) do
      []
    else
      [
        %{
          rule: :core,
          subject: "core (" <> View.count(MapSet.size(core_files), "file", "files") <> ")",
          score: summary.score[:core],
          threshold: thresholds[:core],
          passed: not Enum.any?(failures, &(&1.rule == :core))
        }
      ]
    end
  end

  defp changed_rules(:run, _core_files, summary, thresholds, failures) do
    [changed_rule("the run", summary.score[:run], thresholds, failed?(failures, nil))]
  end

  defp changed_rules(_per_file, core_files, summary, thresholds, failures) do
    for {file, score} <- Enum.sort(summary.score[:files] || %{}),
        not MapSet.member?(core_files, file) do
      changed_rule(file, score, thresholds, failed?(failures, file))
    end
  end

  defp failed?(failures, file),
    do: Enum.any?(failures, &(&1.rule == :changed and &1[:file] == file))

  defp changed_rule(subject, score, thresholds, failed) do
    %{
      rule: :changed,
      subject: subject,
      score: score,
      threshold: thresholds[:changed],
      passed: not failed
    }
  end

  defp other_failures(failures, counts) do
    for %{rule: rule} = failure <- failures, rule in [:no_coverage, :incomplete] do
      %{
        rule: rule,
        subject: other_subject(failure, counts),
        score: nil,
        threshold: nil,
        passed: false
      }
    end
  end

  defp other_subject(%{rule: :incomplete}, counts),
    do: View.count(Map.get(counts, :pending, 0), "mutant", "mutants") <> " not run"

  defp other_subject(failure, _counts),
    do: (failure[:mutant_id] || failure[:file] || "the run") <> " has no covering test"

  @doc """
  The survivors of `run` (`Juggernaut.View.survivors/2`), new ones first (core first
  within each group), each with `new` as in `Juggernaut.Report.Data.mutant/4`.
  """
  @spec survivors(Run.t(), MapSet.t() | nil, View.options()) :: [map()]
  def survivors(run, new_keys, options) do
    run
    |> View.survivors(options)
    |> Enum.map(fn {mutant, result, shown} -> survivor(mutant, result, shown, new_keys) end)
    |> Enum.with_index()
    |> Enum.sort_by(fn {survivor, index} -> {survivor.new != true, index} end)
    |> Enum.map(&elem(&1, 0))
  end

  defp survivor(%Mutant{} = mutant, result, shown, new_keys) do
    %{
      id: mutant.id,
      hash: View.hash(mutant.id),
      file: mutant.file,
      line: Mutant.line(mutant),
      function: Mutant.mfa(mutant),
      family: View.family(mutant),
      shown: shown,
      core: mutant.core?,
      new: new_keys && MapSet.member?(new_keys, mutant.key),
      tests: length(result.tests)
    }
  end
end
