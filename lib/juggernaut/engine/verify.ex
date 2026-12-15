defmodule Juggernaut.Engine.Verify do
  @moduledoc """
  The verification of cached kills (design notes §10.10, HOL-610), in the gate lane
  before the main jobs run (the release lane reads no cache).

  A result the cache gives is reused because nothing it rests on seems to have changed.
  What the cache cannot see (code a test file runs as it loads, written in a way no rule
  reads) can make a reused kill stale. A stale survivor can only fail a gate (and
  `no_coverage` results are never cached); a stale kill can pass one that should fail. So
  no gate verdict rests on a kill only the cache saw: each one runs again, on its killing
  test (its `killed_by`, else the tests it recorded), against the mutant in this run's build.

  A verification is exactly the killing-test step of the mutant's normal fresh job: the
  same per-test timeout and job deadline (the normal job's, from the first baseline, which
  runs the held mutants' normal tests), the same control (review round 2, E1/E2: a
  verification timed by the killing test alone cut a test off where the normal job would
  not, and what that run left behind decided the next one).

    * **killed again**, by anything but a timeout, and with no timeout on the way (a
      verification job that times out is not run again, `Juggernaut.Runner`): the reused
      result stands, marked `verified`, with the kill evidence of this run;
    * **not killed** (survived, unproven, not run, or killed by a timeout): it is measured
      fresh with its normal selection, in the same run;
    * **a harness error**: that result replaces the kill, so the run reports it (exit 3)
      and never keeps a kill it could not verify;
    * **a timeout kill**, a kill whose killing test is no longer runnable or no longer in
      its normal job, or a kill whose normal job is the boot lane's: measured fresh,
      without a verification run.

  Survivors and every other status the cache gives are reused as before. Nothing is
  verified in the inner lane, when the run reads no cache, or when the request turns it
  off (`verify?: false`, tests only).
  """

  alias Juggernaut.Mutant
  alias Juggernaut.Result
  alias Juggernaut.Runner.Schedule
  alias Juggernaut.TestRef

  @typedoc """
  What the verification did with the kills the cache gave (the run's
  `summary.reused.verify`): `verified` stand; `remeasured` were measured fresh (a timeout
  kill, a boot-lane mutant, a killing test no longer runnable or no longer selected, a
  verification that did not kill or did not run); `failed` is how many of those were
  measured fresh because their verification ran and did not kill or their killing test
  is gone; `errors` gave a harness error, in the verification or in the baseline of the
  tests of the mutants measured fresh (those count there only).
  """
  @type counts :: %{
          verified: non_neg_integer(),
          remeasured: non_neg_integer(),
          failed: non_neg_integer(),
          errors: non_neg_integer()
        }

  @typedoc """
  Why a cached kill is measured fresh without a verification run: a timeout kill, a
  killing test gone (`:missing`: no longer runnable, or not in the mutant's normal job),
  or a mutant whose normal job is the boot lane's, which no job of tests repeats.
  """
  @type fresh_reason :: :timeout | :missing | :boot

  @typedoc """
  The cache's results split for verification: `kept` stand as they are; `held` are the
  kills to verify, each with its killing tests; `fresh` are measured fresh, each with why.
  """
  @type split :: %{
          kept: [Result.t()],
          held: [{Result.t(), [Schedule.test_id()]}],
          fresh: [{Result.t(), fresh_reason()}]
        }

  @typedoc "The outcome of the verification runs: the results to put, the mutants to measure."
  @type outcome :: %{
          verified: [Result.t()],
          errors: [Result.t()],
          failed: [String.t()],
          unrun: [String.t()]
        }

  @doc """
  Whether a run verifies the kills its cache gives: in any lane but the inner, when
  the run reads the cache (`mode` not `:off`) and the request does not turn it off.
  """
  @spec wanted?(%{lane: atom(), verify?: boolean()}, atom()) :: boolean()
  def wanted?(%{lane: lane, verify?: verify?}, mode),
    do: lane != :inner and verify? and mode != :off

  @doc "Whether a result the cache gives is one the gate does not take as it is: a kill."
  @spec candidate?(Result.t()) :: boolean()
  def candidate?(%Result{status: :killed}), do: true
  def candidate?(%Result{}), do: false

  @doc """
  The results the cache gave (`reused`) split by what a verifying run does with them
  (`t:split/0`). `runnable` is every test the run can run.
  """
  @spec split([Result.t()], [Schedule.test_id()]) :: split()
  def split(reused, runnable) do
    runnable = MapSet.new(runnable)

    split =
      Enum.reduce(reused, %{kept: [], held: [], fresh: []}, fn result, acc ->
        {key, entry} = place(result, runnable)
        Map.update!(acc, key, &[entry | &1])
      end)

    Map.new(split, fn {key, list} -> {key, Enum.reverse(list)} end)
  end

  defp place(%Result{status: :killed, kill_kind: :timeout} = result, _runnable),
    do: {:fresh, {result, :timeout}}

  defp place(%Result{status: :killed} = result, runnable) do
    case Enum.filter(killers(result), &MapSet.member?(runnable, &1)) do
      [] -> {:fresh, {result, :missing}}
      tests -> {:held, {result, tests}}
    end
  end

  defp place(result, _runnable), do: {:kept, result}

  @doc """
  The split narrowed to the kills a job of tests can verify, given `normal`, the
  `Schedule.plan/2` of the held mutants: each held kill keeps the killing tests its normal
  job runs. One with none of them there (`:missing`), or whose normal job is the boot
  lane's (`:boot`, a warm-first job included), joins `fresh`.
  """
  @spec matched(split(), %{:jobs => [map()], :boot => [Mutant.t()], optional(atom()) => term()}) ::
          split()
  def matched(split, %{jobs: jobs, boot: boot}) do
    booted = MapSet.new(boot, & &1.id)
    normal = Map.new(jobs, &{&1.mutant.id, &1})

    {held, fresh} =
      Enum.reduce(split.held, {[], []}, fn {result, tests}, {held, fresh} ->
        case match(result.mutant_id, tests, normal, booted) do
          [_ | _] = tests -> {[{result, tests} | held], fresh}
          reason -> {held, [{result, reason} | fresh]}
        end
      end)

    %{split | held: Enum.reverse(held), fresh: split.fresh ++ Enum.reverse(fresh)}
  end

  defp match(id, tests, normal, booted) do
    cond do
      MapSet.member?(booted, id) -> :boot
      match?(%{selection: :warm_first}, normal[id]) -> :boot
      normal[id] == nil -> :missing
      true -> with [] <- Enum.filter(tests, &(&1 in normal[id].tests)), do: :missing
    end
  end

  @doc "The tests that killed `result`: its `killed_by`, else the tests it recorded."
  @spec killers(Result.t()) :: [Schedule.test_id()]
  def killers(%Result{killed_by: %TestRef{module: module, name: name}}), do: [{module, name}]
  def killers(%Result{tests: tests}), do: tests |> Enum.map(&{&1.module, &1.name}) |> Enum.uniq()

  @doc """
  The verification job of each held kill (`t:split/0`, `matched/2`): its mutant on its
  killing tests, selection `:verify` (`Schedule.job/3` with the run's schedule options),
  with the limits of its normal job of `normal` (by mutant id): each lane's per-test
  timeout and job deadline are those the mutant's normal job gives that lane.
  """
  @spec jobs([{Result.t(), [Schedule.test_id()]}], %{String.t() => map()}, keyword()) ::
          [map()]
  def jobs(held, normal, opts) do
    for {result, tests} <- held do
      job = normal[result.mutant_id]
      job.mutant |> Schedule.job(%{selection: :verify, tests: tests}, opts) |> limits(job)
    end
  end

  # A verification job with only integration tests is timed by its integration lane (as
  # `Schedule.lanes/2` times a job with no unit test).
  defp limits(job, normal) do
    integration = if job.integration == [], do: nil, else: normal.integration_timeouts

    {timeout_ms, deadline_ms} =
      if length(job.tests) > length(job.integration),
        do: {normal.timeout_ms, normal.deadline_ms},
        else: normal.integration_timeouts || {normal.timeout_ms, normal.deadline_ms}

    %{job | timeout_ms: timeout_ms, deadline_ms: deadline_ms, integration_timeouts: integration}
  end

  @doc """
  What the verification runs' results (`again`, by mutant id) make of the held kills:

    * killed again by anything but a timeout: the reused result stands, `verified`, with
      this run's kill evidence (`kill_kind`, `test_lane`, `killed_by`, `control`,
      `control_failure`, `reason`, `signals`, `worker`); its `reused_from`, `selection`,
      `tests` and recorded duration stay, so the cache never writes it again;
    * a harness error: it replaces the kill;
    * killed by a timeout, survived, unproven: `failed`, measured fresh. A verification
      runs the killing test alone, with the normal job's limits; a timeout there is not
      run again (`Juggernaut.Runner`), and is no kill (HOL-610, reviews B1 and E1/E2);
    * not run (no result, or `pending`: the budget was spent): `unrun`, measured fresh.
  """
  @spec outcome([{Result.t(), [Schedule.test_id()]}], %{String.t() => Result.t()}) ::
          outcome()
  def outcome(held, again) do
    acc = %{verified: [], errors: [], failed: [], unrun: []}

    held
    |> Enum.reverse()
    |> Enum.reduce(acc, fn {result, _tests}, acc ->
      {key, entry} = judged(result, Map.get(again, result.mutant_id))
      Map.update!(acc, key, &[entry | &1])
    end)
  end

  @evidence [
    :kill_kind,
    :test_lane,
    :killed_by,
    :control,
    :control_failure,
    :reason,
    :signals,
    :worker
  ]

  defp judged(cached, %Result{status: :killed, kill_kind: kind} = again) when kind != :timeout,
    do: {:verified, struct!(cached, [verified: true] ++ Keyword.new(Map.take(again, @evidence)))}

  defp judged(_cached, %Result{status: :harness_error} = error), do: {:errors, error}

  defp judged(cached, %Result{status: status}) when status in [:killed, :survived, :unproven],
    do: {:failed, cached.mutant_id}

  defp judged(cached, _not_run), do: {:unrun, cached.mutant_id}

  @doc "The mutants of `outcome` to measure fresh: those whose verification failed or did not run."
  @spec remeasured(outcome()) :: [String.t()]
  def remeasured(outcome), do: outcome.failed ++ outcome.unrun

  @doc """
  The run's counts (`t:counts/0`) of a split and the outcome of its verification.
  `errored` are the mutants of `remeasured/1` it could not measure fresh, since the
  baseline of their tests failed: they count as `errors` only.
  """
  @spec counts(split(), outcome(), [String.t()]) :: counts()
  def counts(split, outcome, errored \\ []) do
    missing = Enum.count(split.fresh, &(elem(&1, 1) == :missing))
    outcome = %{outcome | failed: outcome.failed -- errored, unrun: outcome.unrun -- errored}

    %{
      verified: length(outcome.verified),
      remeasured: length(split.fresh) + length(remeasured(outcome)),
      failed: missing + length(outcome.failed),
      errors: length(outcome.errors) + length(errored)
    }
  end

  @doc "The counts of a run that verified nothing."
  @spec none() :: counts()
  def none, do: %{verified: 0, remeasured: 0, failed: 0, errors: 0}
end
