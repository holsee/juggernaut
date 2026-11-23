defmodule Juggernaut.Report.Tests do
  @moduledoc """
  The test effectiveness page's data (`DESIGN.md` §11), from the mutant jobs this run
  ran (a selection other than none, not reused: `Juggernaut.Report.Data.job?/1`).

  For each test that ran in a job: `jobs` (jobs it ran in), `kills` (mutants it killed,
  as the recorded killing test), `sole` (mutants it killed as the only failing test
  among the tests the job ran) and `total_ms` (its recorded durations summed over those
  jobs). Then three lists:

    * `never_kill` - tests that ran in jobs but killed nothing, costliest first;
    * `sole_killers` - tests that alone killed at least one mutant, most first;
    * `slow_killers` - killing tests by their mean duration in the jobs they killed in.

  Reused results ran in another run, so they are counted apart (`reused`) and not here.
  """

  alias Juggernaut.Report.Data
  alias Juggernaut.Run
  alias Juggernaut.View

  @doc "The test effectiveness of `run`."
  @spec build(Run.t()) :: map()
  def build(%Run{} = run) do
    jobs = for m <- run.mutants, r = View.result(run, m), Data.job?(r), do: {m, r}
    tests = jobs |> Enum.reduce(%{}, &add_job/2) |> Map.values() |> Enum.map(&finish/1)

    %{
      basis: "measured by this run's mutant jobs; reused results excluded",
      jobs: length(jobs),
      reused: Enum.count(run.mutants, &(not is_nil(View.result(run, &1).reused_from))),
      tests: Enum.sort_by(tests, &{-&1.total_ms, &1.id}),
      never_kill: tests |> Enum.filter(&(&1.kills == 0)) |> Enum.sort_by(&{-&1.total_ms, &1.id}),
      sole_killers: tests |> Enum.filter(&(&1.sole > 0)) |> Enum.sort_by(&{-&1.sole, &1.id}),
      slow_killers:
        tests |> Enum.filter(&(&1.kills > 0)) |> Enum.sort_by(&{-&1.kill_mean_ms, &1.id})
    }
  end

  defp add_job({mutant, result}, acc) do
    failing = Enum.count(result.tests, &(&1.outcome == :failed))

    Enum.reduce(result.tests, acc, fn test, acc ->
      killer? = not is_nil(result.killed_by) and result.killed_by.id == test.id
      entry = Map.get_lazy(acc, test.id, fn -> new_entry(test) end)
      Map.put(acc, test.id, record(entry, test, killer?, killer? and failing <= 1, mutant.id))
    end)
  end

  defp new_entry(test) do
    test
    |> Data.test_ref()
    |> Map.take([:id, :name, :file, :line])
    |> Map.merge(%{jobs: 0, kills: 0, sole: 0, total_ms: 0, kill_ms: 0, killed: [], solely: []})
  end

  defp record(entry, test, killer?, sole?, mutant_id) do
    ms = test.duration_ms || 0

    %{entry | jobs: entry.jobs + 1, total_ms: entry.total_ms + ms}
    |> kill(killer?, ms, mutant_id)
    |> sole(sole?, mutant_id)
  end

  defp kill(entry, false, _ms, _mutant_id), do: entry

  defp kill(entry, true, ms, mutant_id),
    do: %{
      entry
      | kills: entry.kills + 1,
        kill_ms: entry.kill_ms + ms,
        killed: [mutant_id | entry.killed]
    }

  defp sole(entry, false, _mutant_id), do: entry

  defp sole(entry, true, mutant_id),
    do: %{entry | sole: entry.sole + 1, solely: [mutant_id | entry.solely]}

  defp finish(entry) do
    %{
      entry
      | killed: Enum.sort(entry.killed),
        solely: Enum.sort(entry.solely)
    }
    |> Map.put(:kill_mean_ms, mean(entry.kill_ms, entry.kills))
  end

  defp mean(_ms, 0), do: 0
  defp mean(ms, n), do: div(ms, n)
end
