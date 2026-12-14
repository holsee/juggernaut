defmodule Juggernaut.Summary do
  @moduledoc """
  The scored outcome of a run (design notes §10.7, §14.1).

  `counts` is keyed by status plus `:mutants` (all mutants), `:timeout` (timeout kills),
  `:reused` and `:integration_only` (the kills, as scored, that only an integration test
  made: `Juggernaut.Result.integration_only?/1`; they count as killed too). Scores are percentages, `nil` when nothing was scored. `new_ignores`,
  `triage_claims` and `weakening` (the tests weakened since a cached result's commit,
  `Juggernaut.Cache.Weakening`) are maps with string keys, as they appear in the agent
  JSON (§5.2).
  `reused.recorded_ms` is the sum of the recorded durations of the reused results: the
  only basis on which time saved is ever reported. `reused.miss` says why the cache did not
  answer (`t:Juggernaut.Engine.Reuse.miss/0`; nil when the run did not read it),
  `reused.verify` what a gate run did with the cached kills (`t:Juggernaut.Engine.Verify.counts/0`;
  nil when the run verified none: the inner lane, a run that reads no cache), and
  `cache_written` what the run wrote to it, or why nothing
  (`t:Juggernaut.Engine.Reuse.written/0`; nil for a run recorded before 0.5.0). `timeouts` is the `timeouts` setting
  the run was scored with (`nil` for a run recorded before it was kept). `error` is the
  message of the infrastructure error that ended a run with exit 3 before its verdict
  (`nil` otherwise): such a run is recorded with the phases it got through.
  `signal_deaths` counts, by signal, the worker deaths by a signal while a mutant was on
  (`Juggernaut.Result`'s `signals`; empty for a run recorded before 0.5.2).
  `new_ignores_since` is what the run's ignore comments were compared with to find
  `new_ignores` (`t:ignores_since/0`): nil when there was nothing to compare
  with, and for a run recorded before 0.6.1, which never looked, so that an empty
  `new_ignores` then says nothing.
  """

  @enforce_keys [:verdict, :exit_code]
  defstruct [
    :verdict,
    :exit_code,
    counts: %{},
    kill_kinds: %{},
    score: %{run: nil, core: nil, files: %{}},
    advisory?: false,
    failures: [],
    new_ignores: [],
    new_ignores_since: nil,
    triage_claims: [],
    weakening: [],
    reused: %{results: 0, recorded_ms: 0, miss: nil},
    cache_written: nil,
    wall_ms: 0,
    timeouts: nil,
    error: nil,
    signal_deaths: %{}
  ]

  @verdicts [:pass, :fail, :incomplete, :error]
  @rules [:core, :changed, :no_coverage, :unproven, :incomplete, :empty, :base]
  @count_keys [
    :mutants,
    :killed,
    :survived,
    :no_coverage,
    :timeout,
    :ignored,
    :equivalent,
    :compile_error,
    :unproven,
    :harness_error,
    :pending,
    :reused,
    :integration_only
  ]

  @type verdict :: :pass | :fail | :incomplete | :error
  @type rule :: :core | :changed | :no_coverage | :unproven | :incomplete | :empty | :base
  @type failure :: %{
          rule: rule(),
          file: String.t() | nil,
          mutant_id: String.t() | nil,
          score: float() | nil,
          threshold: number() | nil
        }

  @typedoc """
  What a run's ignore comments were compared with, as the documents show it (string keys):
  the short `commit`, its `basis` (`"base"`, the base of a `--changed` or `--since` run, or
  `"run"`, the commit of an earlier run) and that run's `run_id` (nil for a base).
  """
  @type ignores_since :: %{String.t() => String.t() | nil}

  @type t :: %__MODULE__{
          counts: %{atom() => non_neg_integer()},
          kill_kinds: %{atom() => non_neg_integer()},
          score: %{run: float() | nil, core: float() | nil, files: %{String.t() => float()}},
          verdict: verdict(),
          exit_code: 0..3,
          advisory?: boolean(),
          failures: [failure()],
          new_ignores: [map()],
          new_ignores_since: ignores_since() | nil,
          triage_claims: [map()],
          weakening: [map()],
          reused: %{
            required(:results) => non_neg_integer(),
            required(:recorded_ms) => non_neg_integer(),
            optional(:miss) => Juggernaut.Engine.Reuse.miss() | nil,
            optional(:verify) => Juggernaut.Engine.Verify.counts() | nil
          },
          cache_written: Juggernaut.Engine.Reuse.written() | nil,
          wall_ms: non_neg_integer(),
          timeouts: :killed | :survived | nil,
          error: String.t() | nil,
          signal_deaths: %{String.t() => pos_integer()}
        }

  @doc "Every verdict."
  @spec verdicts() :: [verdict()]
  def verdicts, do: @verdicts

  @doc "Every gate rule a failure can name."
  @spec rules() :: [rule()]
  def rules, do: @rules

  @doc "The keys `counts` may hold."
  @spec count_keys() :: [atom()]
  def count_keys, do: @count_keys
end
