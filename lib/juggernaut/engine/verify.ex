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

    * **killed again**, by anything but a timeout: the reused result stands, marked
      `verified`, with the kill evidence of this run;
    * **not killed** (survived, unproven, not run, or killed only by a timeout, which the
      killing test's own tight timeout can give where the mutant's job would not), or its
      killing test is no longer
      runnable: it is measured fresh with its normal selection, in the same run;
    * **a harness error**: that result replaces the kill, so the run reports it (exit 3)
      and never keeps a kill it could not verify;
    * **a timeout kill**: measured fresh, without a verification run.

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
  kill, a killing test no longer runnable, a verification that did not kill or did not
  run); `failed`
  is how many of those were measured fresh because their verification did not kill or
  their killing test is gone; `errors` gave a harness error.
  """
  @type counts :: %{
          verified: non_neg_integer(),
          remeasured: non_neg_integer(),
          failed: non_neg_integer(),
          errors: non_neg_integer()
        }

  @typedoc "Why a cached kill is measured fresh without a verification run."
  @type fresh_reason :: :timeout | :missing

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

  @doc "The tests that killed `result`: its `killed_by`, else the tests it recorded."
  @spec killers(Result.t()) :: [Schedule.test_id()]
  def killers(%Result{killed_by: %TestRef{module: module, name: name}}), do: [{module, name}]
  def killers(%Result{tests: tests}), do: tests |> Enum.map(&{&1.module, &1.name}) |> Enum.uniq()

  @doc """
  The verification job of each held kill (`t:split/0`): its mutant of `mutants` on its
  killing tests, selection `:verify`, with the run's schedule options (`Schedule.job/3`).
  """
  @spec jobs([{Result.t(), [Schedule.test_id()]}], [Mutant.t()], keyword()) :: [map()]
  def jobs(held, mutants, opts) do
    by_id = Map.new(mutants, &{&1.id, &1})

    for {result, tests} <- held do
      Schedule.job(by_id[result.mutant_id], %{selection: :verify, tests: tests}, opts)
    end
  end

  @doc """
  What the verification runs' results (`again`, by mutant id) make of the held kills:

    * killed again by anything but a timeout: the reused result stands, `verified`, with
      this run's kill evidence (`kill_kind`, `test_lane`, `killed_by`, `control`,
      `control_failure`, `reason`); its `reused_from`, `selection`, `tests` and recorded
      duration stay, so the cache never writes it again;
    * a harness error: it replaces the kill;
    * killed only by a timeout, survived, unproven: `failed`, measured fresh. A
      verification runs only the killing test, so its timeout is that test's alone, tighter
      than the mutant's own job: a timeout there is no kill (HOL-610, review B1);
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

  @evidence [:kill_kind, :test_lane, :killed_by, :control, :control_failure, :reason]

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
  The run's counts (`t:counts/0`) of a split and the outcome of its verification, with
  `errors` more harness errors: those of mutants it measured fresh whose tests' baseline
  failed.
  """
  @spec counts(split(), outcome(), non_neg_integer()) :: counts()
  def counts(split, outcome, errors \\ 0) do
    missing = Enum.count(split.fresh, &(elem(&1, 1) == :missing))

    %{
      verified: length(outcome.verified),
      remeasured: length(split.fresh) + length(remeasured(outcome)),
      failed: missing + length(outcome.failed),
      errors: length(outcome.errors) + errors
    }
  end

  @doc "The counts of a run that verified nothing."
  @spec none() :: counts()
  def none, do: %{verified: 0, remeasured: 0, failed: 0, errors: 0}
end
