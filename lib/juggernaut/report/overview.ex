defmodule Juggernaut.Report.Overview do
  @moduledoc """
  The overview page's data (design notes §11): the recorded verdict, each gate rule with
  the recorded score it was judged on and whether the run's recorded failures name it,
  the counts and kill kinds, the survivors with the new ones first, the mutants killed only
  by integration tests, new ignores, triage claims, reuse and the wall time.

  A rule is shown as failed exactly when the run's summary lists a failure for it; the
  page never re-judges the gate. The run records thresholds only with its failures, so a
  threshold taken from today's configuration instead is marked `:configured`.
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
      thresholds: thresholds(run, options.thresholds),
      timeouts: options.timeouts,
      rules: rules(run, options.thresholds),
      survivors: survivors(run, new_keys, options),
      integration_only: integration_only(run, options),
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
      new_ignores_since: nil,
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
      new_ignores_since: summary.new_ignores_since,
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
  The thresholds the overview shows: for `:core` and `:changed` the one a recorded
  failure of that rule names, else the one in `configured`; for `:per` how the recorded
  changed failures were judged, else `configured[:per]`. Each is `%{value, basis}` with
  `basis` `:recorded` or `:configured`.
  """
  @spec thresholds(Run.t(), keyword()) :: %{atom() => %{value: term(), basis: atom()}}
  def thresholds(%Run{summary: summary}, configured) do
    failures = if summary, do: summary.failures, else: []
    changed = of_rule(failures, :changed)

    %{
      core: value(threshold(of_rule(failures, :core), configured[:core])),
      changed: value(threshold(changed, configured[:changed])),
      per: %{
        value: per(changed, configured[:per]),
        basis: if(changed == [], do: :configured, else: :recorded)
      }
    }
  end

  defp value({value, basis}), do: %{value: value, basis: basis}

  @doc """
  The gate rules of `run`, in order: the core rule (when the run has core mutants or a
  core failure), the changed rule per non-core file or for the whole run, then every
  `no_coverage`, `unproven` and `incomplete` failure. Each has the recorded score, a threshold, its
  `threshold_basis` and `passed`.

  A rule is failed exactly when the run's summary lists a failure for it, and the page
  never re-judges. The run records thresholds only with its failures, so a failed rule
  shows the threshold it was judged against (`threshold_basis: :recorded`). A passing
  rule takes the threshold a failure of the same rule recorded when there is one, and
  otherwise the one in `configured` (today's `.juggernaut.exs`), with
  `threshold_basis: :configured`. Whether the changed rule is per file or per run
  follows the recorded changed failures, and `configured[:per]` only when there are none.
  """
  @spec rules(Run.t(), keyword()) :: [map()]
  def rules(%Run{summary: nil}, _configured), do: []

  def rules(%Run{summary: summary} = run, configured) do
    core_files = View.core_files(run)
    failures = summary.failures

    core_rule(core_files, summary, configured, failures) ++
      changed_rules(core_files, summary, configured, failures) ++
      other_failures(failures, summary.counts)
  end

  defp core_rule(core_files, summary, configured, failures) do
    core_failures = of_rule(failures, :core)

    if Enum.empty?(core_files) and core_failures == [] do
      []
    else
      subject = "core (" <> View.count(MapSet.size(core_files), "file", "files") <> ")"
      threshold = threshold(core_failures, configured[:core])
      [rule(:core, subject, summary.score[:core], threshold, core_failures == [])]
    end
  end

  defp changed_rules(core_files, summary, configured, failures) do
    changed = of_rule(failures, :changed)
    threshold = threshold(changed, configured[:changed])

    case per(changed, configured[:per]) do
      :run ->
        [rule(:changed, "the run", summary.score[:run], threshold, not failed?(changed, nil))]

      :file ->
        for {file, score} <- changed_files(core_files, summary, changed),
            do: file_rule(file, score, Enum.find(changed, &(&1.file == file)), threshold)
    end
  end

  defp file_rule(file, score, nil, threshold), do: rule(:changed, file, score, threshold, true)

  defp file_rule(file, _score, failure, _threshold),
    do: rule(:changed, file, failure.score, recorded(failure), false)

  # The run's own failures say how it judged; the configuration only fills the gap.
  defp per([], configured_per), do: configured_per
  defp per(changed, _configured_per), do: if(failed?(changed, nil), do: :run, else: :file)

  defp changed_files(core_files, summary, changed) do
    recorded = Map.merge(summary.score[:files] || %{}, Map.new(changed, &{&1.file, &1.score}))

    recorded
    |> Enum.reject(fn {file, _score} -> MapSet.member?(core_files, file) end)
    |> Enum.sort()
  end

  defp of_rule(failures, rule), do: Enum.filter(failures, &(&1.rule == rule))

  defp failed?(failures, file), do: Enum.any?(failures, &(&1.file == file))

  defp threshold(failures, configured) do
    case Enum.find(failures, &(not is_nil(&1.threshold))) do
      nil -> {configured, :configured}
      failure -> recorded(failure)
    end
  end

  defp recorded(failure), do: {failure.threshold, :recorded}

  defp rule(rule, subject, score, {threshold, basis}, passed) do
    %{
      rule: rule,
      subject: subject,
      score: score,
      threshold: threshold,
      threshold_basis: basis,
      passed: passed
    }
  end

  defp other_failures(failures, counts) do
    for %{rule: rule} = failure <- failures, rule in [:no_coverage, :unproven, :incomplete] do
      rule(rule, other_subject(failure, counts), failure.score, recorded(failure), false)
    end
  end

  defp other_subject(%{rule: :incomplete, threshold: threshold} = failure, _counts)
       when is_number(threshold),
       do:
         (failure.file || "the run") <>
           " with its mutants left unproven by deaths by signal as survivors"

  defp other_subject(%{rule: :incomplete}, counts),
    do: View.count(Map.get(counts, :pending, 0), "mutant", "mutants") <> " not run"

  defp other_subject(%{rule: :unproven} = failure, _counts),
    do: failure.file <> " has core mutants the build left unproven"

  defp other_subject(failure, _counts),
    do: (failure.mutant_id || failure.file || "the run") <> " has no covering test"

  @doc """
  The survivors of `run` (`Juggernaut.View.survivors/2`), new ones first (core first
  within each group), each with `new` as in `Juggernaut.Report.Data.mutant/5`.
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

  @doc """
  The mutants of `run` killed only by integration tests (`Juggernaut.View.integration_only/2`:
  they count as killed), each with its killing test's id.
  """
  @spec integration_only(Run.t(), View.options()) :: [map()]
  def integration_only(run, options) do
    for {mutant, result} <- View.integration_only(run, options) do
      %{
        id: mutant.id,
        hash: View.hash(mutant.id),
        file: mutant.file,
        line: Mutant.line(mutant),
        function: Mutant.mfa(mutant),
        family: View.family(mutant),
        core: mutant.core?,
        killed_by: result.killed_by && result.killed_by.id
      }
    end
  end
end
