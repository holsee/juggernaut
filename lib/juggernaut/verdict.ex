defmodule Juggernaut.Verdict do
  @moduledoc """
  The gate (design notes §10.7): a run's counts, scores and verdict from its mutants and
  results.

  Score = killed / (killed + survived + no_coverage) × 100, `nil` when nothing is
  scored. Under `timeouts: :survived` a kill of kind `timeout` counts as survived. A
  kill that only an integration test made counts as killed, and is counted apart too
  (`counts.integration_only`).
  Scores are shown rounded down to one decimal (`display/1`, in integers), so a score never
  looks better than it is. Rules compare the exact value, `killed × 100 / scored` as a
  float, against the integer threshold: that is exact while fewer than about 2^50 mutants
  are scored (beyond it the float can round across the threshold), far past any run.

  Rules, each a failure in the summary:

    * `:core` - each file's core mutants scored at least `thresholds.core` (default 100);
    * `:changed` - each file's other mutants (`per: :file`), or all of them together
      (`per: :run`), scored at least `thresholds.changed`;
    * `:no_coverage` - under `no_coverage: :fail`, every mutant no test covers;
    * `:unproven` - under `unproven: :fail` (the default), each core file with a mutant
      the build left `unproven` (`Result` `origin: :build`: the compile budget ran out, or
      it was never compiled), so a core score never rests on mutants that did not run;
      those left by deaths by a signal or by timeouts (`origin` `:signal`, `:timeout`)
      ran, and are judged by `:incomplete` instead;
    * `:base` - under `fail_on_empty`, a changed or since scope that compared HEAD with
      itself (`base_is_head`): its base is HEAD and the working tree held no change;
    * `:empty` - under `fail_on_empty`, a run that scored no mutant (no file), and each
      core file planned whole that scored none (`unscored_core`,
      `Juggernaut.Plan.unscored_core/3`);
    * `:incomplete` - mutants left `pending` (`--fail-fast`, `--max-mutants`,
      `--budget`), with no file or score; or, when no other rule fails, each core or
      changed rule that would fail if every mutant left `unproven` by deaths by a signal
      or by a timeout kill that did not repeat (`Result` `origin` `:signal` or `:timeout`)
      had survived, with the file (`nil` for the run) and the
      score it would have.

  Verdict and exit code: any `harness_error` → `:error`, 3 (survivors are still
  reported); else any `:incomplete` failure (any `pending`, or rules only unproven
  mutants would fail) → `:incomplete`, 1; else any failure → `:fail`, 1; else `:pass`,
  0. The inner lane is advisory: it says so (`advisory?`), with the same exit codes.
  """

  alias Juggernaut.Config
  alias Juggernaut.Mutant
  alias Juggernaut.Result
  alias Juggernaut.Summary

  @doc """
  The summary of `mutants` and their `results` (by mutant id; a mutant without a result
  is pending). Options: `:lane` (default `:gate`), `:wall_ms` (0), and for the `:base` and
  `:empty` rules `:fail_on_empty` (false), `:base_is_head` (false) and `:unscored_core` ([]).
  """
  @spec summarize([Mutant.t()], %{String.t() => Result.t()}, Config.t(), keyword()) ::
          Summary.t()
  def summarize(mutants, results, %Config{} = config, opts \\ []) do
    rows = rows(mutants, results, config)
    failures = failures(rows, config, opts)
    kill_kinds = kill_kinds(rows)
    counts = counts(rows, kill_kinds)
    {verdict, exit_code} = verdict(counts, failures)

    %Summary{
      verdict: verdict,
      exit_code: exit_code,
      counts: counts,
      kill_kinds: kill_kinds,
      score: %{
        run: display(score(rows)),
        core: display(score(Enum.filter(rows, & &1.core?))),
        files:
          rows
          |> Enum.group_by(& &1.file)
          |> Enum.flat_map(fn {file, file_rows} -> file_score(file, file_rows) end)
          |> Map.new()
      },
      advisory?: Keyword.get(opts, :lane) == :inner,
      failures: failures,
      reused: %{
        results: counts.reused,
        recorded_ms: rows |> Enum.filter(& &1.reused?) |> Enum.map(& &1.duration_ms) |> Enum.sum()
      },
      wall_ms: Keyword.get(opts, :wall_ms, 0),
      timeouts: config.timeouts,
      signal_deaths: signal_deaths(rows)
    }
  end

  @doc """
  Whether the gate has already failed whatever the mutants still to run do: the score
  rules fail even if every mutant without a result were killed. `--fail-fast` (on in the
  inner lane) stops there. It reacts only to the results of mutants that ran: the
  `:unproven` rule, whose mutants are known before any runs, fails the run at the end.
  """
  @spec failed_already?([Mutant.t()], %{String.t() => Result.t()}, Config.t()) :: boolean()
  def failed_already?(mutants, results, %Config{} = config) do
    optimistic =
      Map.new(mutants, fn mutant ->
        case Map.get(results, mutant.id) do
          nil -> {mutant.id, %Result{mutant_id: mutant.id, status: :killed}}
          %Result{status: :pending} -> {mutant.id, %Result{mutant_id: mutant.id, status: :killed}}
          result -> {mutant.id, result}
        end
      end)

    # Only the score rules, which fail for sure: a mutant left unproven by deaths by signal
    # may still be killed, and one the build left unproven never ran.
    mutants
    |> rows(optimistic, config)
    |> score_failures(config)
    |> Enum.any?()
  end

  # One row per mutant: what the rules need.
  defp rows(mutants, results, config) do
    for mutant <- mutants do
      result = Map.get(results, mutant.id) || %Result{mutant_id: mutant.id, status: :pending}

      %{
        id: mutant.id,
        file: mutant.file,
        core?: mutant.core?,
        status: result.status,
        kill_kind: result.kill_kind,
        scored?: Result.scored?(result.status),
        killed?: killed?(result, config),
        integration_only?: Result.integration_only?(result),
        reused?: result.reused_from != nil,
        duration_ms: result.duration_ms,
        signals: result.signals,
        origin: result.origin
      }
    end
  end

  # Under `timeouts: :survived` a timeout kill is scored, as a survivor.
  defp killed?(%Result{status: :killed, kill_kind: :timeout}, %Config{timeouts: :survived}),
    do: false

  defp killed?(%Result{status: status}, _config), do: status == :killed

  # The killed and the scored mutants among `rows`, `nil` when none is scored.
  defp score(rows) do
    scored = Enum.filter(rows, & &1.scored?)

    case length(scored) do
      0 -> nil
      n -> {Enum.count(scored, & &1.killed?), n}
    end
  end

  @doc """
  A score as shown: `killed` of `scored` mutants as a percentage rounded down to one
  decimal, so it never looks better than it is (`nil` when nothing is scored). It is
  computed in integers: `Float.floor/2` floors the binary value, so it showed 3 of 125
  (2.4) as 2.3.
  """
  @spec display({non_neg_integer(), pos_integer()} | nil) :: float() | nil
  def display(nil), do: nil
  def display({killed, scored}), do: div(killed * 1000, scored) / 10

  defp file_score(file, rows) do
    case score(rows) do
      nil -> []
      score -> [{file, display(score)}]
    end
  end

  defp failures(rows, config, opts) do
    failed = rule_failures(rows, config) ++ empty_failures(rows, opts)
    failed ++ incomplete_failures(rows) ++ undecided_failures(rows, config, failed)
  end

  # HOL-185: under `fail_on_empty`, a run that measured nothing fails: its scope compared
  # HEAD with itself (`:base`, `Juggernaut.Plan` `base_is_head`), it scored no mutant (`:empty`,
  # no file), or a core file planned whole scored none (`:empty`, the file).
  defp empty_failures(rows, opts) do
    if opts[:fail_on_empty] do
      base =
        if opts[:base_is_head],
          do: [failure(:base, nil, nil, nil, nil)],
          else: []

      run = if score(rows) == nil, do: [failure(:empty, nil, nil, nil, nil)], else: []

      files =
        for file <- Keyword.get(opts, :unscored_core, []),
            do: failure(:empty, file, nil, nil, nil)

      base ++ run ++ files
    else
      []
    end
  end

  defp rule_failures(rows, config),
    do: score_failures(rows, config) ++ unproven_failures(rows, config)

  defp score_failures(rows, config) do
    core_failures(rows, config) ++
      changed_failures(rows, config) ++ no_coverage_failures(rows, config)
  end

  # A mutant whose worker died by a signal from outside twice is unproven, and so is a
  # timeout kill that did not repeat (`Juggernaut.Runner`, HOL-188): the mirror of
  # failed_already?/3. When the rules pass, but would fail with those mutants counted as
  # survived, the run is incomplete: each rule that would fail is named with the score it
  # would have. A mutant the build left unproven (origin `:build`) never ran: it is judged
  # by `:unproven`, not here. Those left by timeouts ran, as those left by signals did.
  defp undecided_failures(rows, config, []) do
    rows
    |> Enum.map(fn
      %{status: :unproven, origin: origin} = row when origin in [:signal, :timeout] ->
        %{row | scored?: true, killed?: false}

      row ->
        row
    end)
    |> rule_failures(config)
    |> Enum.map(&%{&1 | rule: :incomplete})
  end

  defp undecided_failures(_rows, _config, _failed), do: []

  defp core_failures(rows, config) do
    threshold = config.thresholds[:core]

    rows
    |> Enum.filter(& &1.core?)
    |> below(threshold, :core)
  end

  defp changed_failures(rows, config) do
    threshold = config.thresholds[:changed]
    other = Enum.reject(rows, & &1.core?)

    case config.thresholds[:per] do
      :file -> below(other, threshold, :changed)
      :run -> rule(nil, score(other), threshold, :changed)
    end
  end

  defp below(rows, threshold, rule) do
    rows
    |> Enum.group_by(& &1.file)
    |> Enum.sort()
    |> Enum.flat_map(fn {file, file_rows} -> rule(file, score(file_rows), threshold, rule) end)
  end

  defp rule(file, {killed, scored} = score, threshold, rule)
       when killed * 100 / scored < threshold,
       do: [failure(rule, file, nil, display(score), threshold)]

  defp rule(_file, _score, _threshold, _rule), do: []

  defp no_coverage_failures(rows, %Config{no_coverage: :fail}) do
    for %{status: :no_coverage} = row <- rows,
        do: failure(:no_coverage, row.file, row.id, nil, nil)
  end

  defp no_coverage_failures(_rows, _config), do: []

  # A core file with a mutant the build left unproven fails under `unproven: :fail`, once.
  # One left by deaths by a signal or by timeouts ran, and is judged by `:incomplete`.
  defp unproven_failures(rows, %Config{unproven: :fail}) do
    for %{status: :unproven, core?: true, origin: :build, file: file} <- rows,
        uniq: true,
        do: failure(:unproven, file, nil, nil, nil)
  end

  defp unproven_failures(_rows, _config), do: []

  defp incomplete_failures(rows) do
    if Enum.any?(rows, &(&1.status == :pending)),
      do: [failure(:incomplete, nil, nil, nil, nil)],
      else: []
  end

  defp failure(rule, file, mutant_id, score, threshold),
    do: %{rule: rule, file: file, mutant_id: mutant_id, score: score, threshold: threshold}

  defp counts(rows, kill_kinds) do
    by_status = Enum.frequencies_by(rows, & &1.status)
    statuses = Map.new(Result.statuses(), &{&1, Map.get(by_status, &1, 0)})

    Map.merge(statuses, %{
      mutants: length(rows),
      timeout: kill_kinds.timeout,
      reused: Enum.count(rows, & &1.reused?),
      integration_only: Enum.count(rows, &(&1.killed? and &1.integration_only?))
    })
  end

  # The worker deaths by a signal this run saw with a mutant on; a reused result's were an
  # earlier run's.
  defp signal_deaths(rows) do
    rows
    |> Enum.reject(& &1.reused?)
    |> Enum.flat_map(& &1.signals)
    |> Enum.frequencies()
  end

  defp kill_kinds(rows) do
    by_kind = rows |> Enum.filter(&(&1.status == :killed)) |> Enum.frequencies_by(& &1.kill_kind)
    Map.new(Result.kill_kinds(), &{&1, Map.get(by_kind, &1, 0)})
  end

  # A pending mutant always gives an incomplete failure; one from unproven mutants comes
  # only when no other rule fails.
  defp verdict(counts, failures) do
    cond do
      counts.harness_error > 0 -> {:error, 3}
      Enum.any?(failures, &(&1.rule == :incomplete)) -> {:incomplete, 1}
      failures != [] -> {:fail, 1}
      true -> {:pass, 0}
    end
  end
end
