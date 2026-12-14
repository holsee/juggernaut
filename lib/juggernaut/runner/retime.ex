defmodule Juggernaut.Runner.Retime do
  @moduledoc """
  What a kill that rests only on a timeout needs next (HOL-473): a pure decision on what
  its job has seen so far, used by every path that can end in a timeout kill
  (`Juggernaut.Runner`: a warm job, its control and the control's recovery, a
  reconfirmation, a boot-lane job).

  A timeout can come from the mutant or from the VM: code that sets itself up on first
  use (a library's cache, a lazy table, a dependency's modules loading) makes the first
  run of a test on a VM slower than any later one, and no flag about the worker says
  which tests have paid that cost on it. So a timeout kill is believed only when the test
  that timed out has passed with no mutant on that same VM before the mutant ran there:

    1. the mutant's first timeout kill asks for its tests with no mutant (`{:clean,
       :kill}`, the kill's runs replayed, as a control does: in the gate and release lanes
       it is the control), then the mutant again (`:mutant`) on that VM;
    2. a second timeout on a test that has not passed there with no mutant (the replay
       stops where the kill did, so a later test may meet its own set-up) asks for the
       whole job with no mutant (`{:clean, :job}`), then the mutant once more;
    3. a third such timeout is never scored: `:unproven`.

  When no warm VM can be had (a job that drifts recycles its worker after every run, so the
  mutant runs again as the first job on a fresh VM), it compares like with like: a run
  with no mutant that was the first job on a fresh VM and passed, and the mutant as the
  first job on a fresh VM timing out on a test that passed there, make the kill stand.

  The first run with no mutant that times out is made once more, with the same tests: on a
  fresh VM (the mutant passed its deadline, or drifted) a set-up that outlasts the limit
  times it out, and is done, or further on, the next time. A second one in the same job
  gives `:unproven`: no VM where those tests pass in time could be had. One that fails
  otherwise gives `:failed`: the test fails without the mutant, which the caller handles as
  a control that failed. Any other verdict of the mutant (it survived, an assertion killed
  it) stands as soon as it is seen.

  So a job sees at most six entries: three runs of the mutant, and three with no mutant.
  """

  @type test :: {module(), atom()}
  @typedoc """
  A run's VM (any term that is equal for runs on the same VM) and whether the run was
  the first job on it (`cold`).
  """
  @type vm :: term()
  @type seen ::
          {:mutant, %{vm: vm(), cold: boolean(), timed_out: [test()] | nil}}
          | {:clean, %{passed: [{vm(), boolean(), [test()]}], result: clean_result()}}
  @type clean_result :: :passed | :timed_out | :failed
  @type step :: :stands | :unproven | :failed | :mutant | {:clean, :kill | :job}

  @doc """
  The next step, or the verdict, for what a job has `seen`, oldest first:

    * `{:mutant, %{vm:, cold:, timed_out:}}` - a run of the mutant: `timed_out` the tests
      a timeout kill rests on (the test that timed out, or what ran past the deadline),
      `nil` for any other verdict;
    * `{:clean, %{passed:, result:}}` - runs with no mutant: `passed` each run that passed,
      with its VM, whether it was the first job there and its tests, and `result` whether
      they all passed, one timed out or one failed otherwise.

  `:stands` - the mutant's last verdict stands; `:unproven` - it is never scored killed;
  `:failed` - the tests fail without the mutant; `:mutant` or `{:clean, :kill | :job}` -
  the run to make next.
  """
  @spec next([seen()]) :: step()
  def next(seen) do
    case List.last(seen) do
      {:mutant, %{timed_out: nil}} -> :stands
      {:mutant, mutant} -> timed_out(mutant, seen)
      {:clean, %{result: :passed}} -> :mutant
      {:clean, %{result: :timed_out}} -> clean_again(seen)
      {:clean, %{result: :failed}} -> :failed
    end
  end

  defp timed_out(mutant, seen) do
    cond do
      warm?(mutant, Enum.drop(seen, -1)) or fresh?(mutant, seen) -> :stands
      mutants(seen) <= 2 -> {:clean, scope(seen)}
      true -> :unproven
    end
  end

  defp clean_again(seen) do
    case Enum.count(seen, &match?({:clean, %{result: :timed_out}}, &1)) do
      1 -> {:clean, scope(seen)}
      _more -> :unproven
    end
  end

  # What runs with no mutant: the kill's runs after the mutant's first, else the whole job.
  defp scope(seen), do: if(mutants(seen) == 1, do: :kill, else: :job)

  # Every test the kill rests on passed with no mutant on its VM before it ran there.
  defp warm?(%{vm: vm, timed_out: tests}, before) do
    passed =
      for {:clean, %{passed: passed}} <- before,
          {^vm, _cold, run} <- passed,
          test <- run,
          into: MapSet.new(),
          do: test

    Enum.all?(tests, &MapSet.member?(passed, &1))
  end

  # Like with like, where no warm VM was had: the mutant timed out as the first job on a
  # fresh VM on tests that one run with no mutant passed as the first job on another.
  defp fresh?(%{cold: true, vm: vm, timed_out: tests}, seen) do
    Enum.any?(passes(seen), fn {other, cold, run} ->
      cold and other != vm and Enum.all?(tests, &(&1 in run))
    end)
  end

  defp fresh?(_mutant, _seen), do: false

  defp passes(seen), do: for({:clean, %{passed: passed}} <- seen, run <- passed, do: run)

  defp mutants(seen), do: Enum.count(seen, &match?({:mutant, _}, &1))
end
