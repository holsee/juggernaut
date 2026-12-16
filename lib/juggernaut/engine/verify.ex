defmodule Juggernaut.Engine.Verify do
  @moduledoc """
  The verification of cached kills (design notes §10.10, HOL-610), in the gate lane (the
  release lane reads no cache).

  A result the cache gives is reused because nothing it rests on seems to have changed.
  What the cache cannot see (code a test file runs as it loads, written in a way no rule
  reads, an environment variable, a file on disk) can make a reused result stale. So a
  gate never counts a cached kill: in a gate run, every cached kill is measured again by
  the mutant's normal job, in the normal queue, with its recorded killing test
  (`killed_by`) as the job's killer, so that test runs first: the cached killer is struck
  first, over the killer the last scored run names (`Juggernaut.Engine.killers/1`). Every
  kill it counts was measured in this build by the job a `--no-cache` run would run whose
  history named the same killers, after the same baseline: the baseline of a gate run is
  a `--no-cache` run's, the tests of its reused survivors included, so a test that now
  fails stops it as it stops a run with no cache.

  One exception predates 0.6.0, and a fix is planned: a gate that may write the cache
  traces the calls of each mutant-on run (the footprint a cached result rests on), which
  slows call-heavy code, while the job's deadline comes from untraced baseline durations,
  and a run past its deadline is not run again. So a mutant that only slows code can be
  killed by its deadline in such a gate and survive a `--no-cache` run. To check, use
  `--no-cache`, the release lane, or `timeouts: :survived`.

  Its result is then a fresh result of this build by construction: the same tests, lanes,
  limits, order, retime, control and recycling as any fresh job (review rounds 1 to 3
  each found a way a separate verification job differed from it). A kill again is marked
  `verified`; anything else is the fresh result as it is.

  Survivors and every other status the cache gives (`no_coverage` results are never
  cached) are reused, and their jobs do not run. A reused survivor can only lower the
  score, with one condition: a gate assumes that tests share no state outside the VM
  between jobs (files, a shared tmp dir; the run warns of the shared tmp dirs it can
  see). In a suite that does share such state, the jobs around a reused survivor's can
  resolve otherwise than in a `--no-cache` run, which runs that job; a `--no-cache` gate
  is the way to check such a suite. Nothing is verified in the inner lane, when the run
  reads no cache, or when the request turns it off (`verify?: false`, tests only).
  """

  alias Juggernaut.Mutant
  alias Juggernaut.Result
  alias Juggernaut.TestRef

  @typedoc """
  What the run did with the kills the cache gave (the run's `summary.reused.verify`):
  `remeasured` were measured again, every one; of those, `verified` were killed again,
  `failed` were not (survived, unproven, any status but a kill, a harness error or
  `pending`), and `errors` ended in a harness error. One left `pending` (the budget was
  spent, `--max-mutants`, fail-fast) is in `remeasured` only.
  """
  @type counts :: %{
          verified: non_neg_integer(),
          remeasured: non_neg_integer(),
          failed: non_neg_integer(),
          errors: non_neg_integer()
        }

  @typedoc "The cache's results split for verification: `kept` stand; `held` are measured again."
  @type split :: %{kept: [Result.t()], held: [Result.t()]}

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

  @doc "The results the cache gave (`reused`) split into those kept and the kills held."
  @spec split([Result.t()]) :: split()
  def split(reused) do
    {held, kept} = Enum.split_with(reused, &candidate?/1)
    %{kept: kept, held: held}
  end

  @doc """
  The killer of each held kill's mutant, by mutant key (as `Juggernaut.Engine.killers/1`
  gives a previous run's): its `killed_by`. A kill with none (a crash before any test
  failed) gives no killer.
  """
  @spec killers([Result.t()], [Mutant.t()]) :: %{String.t() => {module(), atom()}}
  def killers(held, mutants) do
    keys = Map.new(mutants, &{&1.id, &1.key})

    for %Result{mutant_id: id, killed_by: %TestRef{module: module, name: name}} <- held,
        Map.has_key?(keys, id),
        into: %{},
        do: {keys[id], {module, name}}
  end

  @doc "`result` marked `verified` when it is a kill again of a held mutant (`held`, ids)."
  @spec mark(Result.t(), MapSet.t(String.t()) | nil) :: Result.t()
  def mark(%Result{status: :killed, mutant_id: id} = result, %MapSet{} = held) do
    if MapSet.member?(held, id), do: %{result | verified: true}, else: result
  end

  def mark(result, _held), do: result

  @doc "The counts (`t:counts/0`) of the held mutants `held` (ids) in `results`, by mutant id."
  @spec counts(MapSet.t(String.t()), %{String.t() => Result.t()}) :: counts()
  def counts(held, results) do
    statuses = for id <- held, result = results[id], do: result.status

    %{
      verified: Enum.count(statuses, &(&1 == :killed)),
      remeasured: MapSet.size(held),
      failed: Enum.count(statuses, &(&1 not in [:killed, :harness_error, :pending])),
      errors: Enum.count(statuses, &(&1 == :harness_error))
    }
  end
end
