defmodule Juggernaut.Engine.Reconfirm do
  @moduledoc """
  The reconfirmation of core survivors (design notes §10.8), in the gate and release
  lanes once the main jobs have run.

  A mutant of a core file that survived its selected tests runs again on a fresh worker
  (`fresh?: true`: its worker is recycled first) with every test of the test files whose
  coverage probe hit its source file. Killed there, its result is replaced: status
  killed, selection `:reconfirm`, the reason "a selection miss" (for `profile`).
  Survived there (or no test file covers it), its first result stands. Any other result
  there (a `harness_error`: the worker failed, or the control failed on a fresh worker)
  replaces the survivor, so the run reports it (exit 3) instead of a survivor it could
  not confirm. Nothing is
  reconfirmed in the inner lane, when the request turns it off (`check`), or when
  dispatch stopped early.
  """

  alias Juggernaut.Coverage
  alias Juggernaut.Mutant
  alias Juggernaut.Result
  alias Juggernaut.Runner
  alias Juggernaut.Runner.Schedule

  @miss_reason "a selection miss: killed on a fresh worker by the tests of every file " <>
                 "that covers it"

  @doc "The reason a result killed on reconfirmation carries."
  @spec miss_reason() :: String.t()
  def miss_reason, do: @miss_reason

  @doc """
  Whether reconfirmation runs: in the gate and release lanes, when `reconfirm?` is on
  and the main dispatch did not stop early (`stopped` is its reason, or `nil`).
  """
  @spec wanted?(%{lane: atom(), reconfirm?: boolean()}, String.t() | nil) :: boolean()
  def wanted?(%{lane: lane, reconfirm?: reconfirm?}, stopped),
    do: lane != :inner and reconfirm? and stopped == nil

  @doc "Whether `result` of `mutant` is one reconfirmation would run again."
  @spec candidate?(Result.t() | nil, Mutant.t()) :: boolean()
  def candidate?(%Result{status: :survived}, %Mutant{core?: true}), do: true
  def candidate?(_result, _mutant), do: false

  @doc """
  The reconfirmation jobs of the main jobs of `plan` (`Juggernaut.Engine`'s plan: its
  `:jobs`, `:inventory`, `:coverage` and `:schedule_opts`), given their `results` by
  mutant id: one per core survivor with covering tests, in the main jobs' order.
  """
  @spec jobs(map(), %{String.t() => Result.t()}) :: [map()]
  def jobs(plan, results) do
    for job <- plan.jobs,
        candidate?(results[job.mutant.id], job.mutant),
        tests <- [covering_tests(job.mutant.file, plan)],
        tests != [] do
      job.mutant
      |> Schedule.job(%{selection: :reconfirm, tests: tests, reason: nil}, plan.schedule_opts)
      |> Map.put(:fresh?, true)
    end
  end

  @doc """
  Every runnable test of the test files whose probe hit `file` (the coverage index's
  `hit_sources`), sorted.
  """
  @spec covering_tests(String.t(), map()) :: [Schedule.test_id()]
  def covering_tests(file, plan) do
    by_file = Coverage.inventory(plan.inventory)

    plan.coverage.index.files
    |> Enum.filter(fn {_test_file, record} -> file in record.hit_sources end)
    |> Enum.flat_map(fn {test_file, _record} -> Map.get(by_file, test_file, []) end)
    |> Enum.sort()
  end

  @doc """
  Runs the reconfirmation jobs on `workers` (`Juggernaut.Runner.run/3` with `opts`) and
  returns the results that replace a survivor's (`replacements/1`).
  """
  @spec run(map(), [Runner.worker()], %{String.t() => Result.t()}, keyword()) :: [Result.t()]
  def run(plan, workers, results, opts) do
    case jobs(plan, results) do
      [] -> []
      jobs -> jobs |> Runner.run(workers, opts) |> Map.fetch!(:results) |> replacements()
    end
  end

  @doc """
  The reconfirmation results that replace a survivor's, by mutant id: every one that is
  not `survived`. A kill carries the miss reason; any other (a `harness_error`, a
  `pending`) keeps its own, so a reconfirmation that could not decide is never dropped
  in favour of the survivor it was checking.
  """
  @spec replacements(%{String.t() => Result.t()}) :: [Result.t()]
  def replacements(again) do
    for {_id, %Result{status: status} = result} <- Enum.sort(again), status != :survived do
      if status == :killed, do: %{result | reason: @miss_reason}, else: result
    end
  end
end
