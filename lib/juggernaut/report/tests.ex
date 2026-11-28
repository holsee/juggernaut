defmodule Juggernaut.Report.Tests do
  @moduledoc """
  The test effectiveness page's data (design notes §11), from the mutant jobs this run
  ran (a selection other than none, not reused: `Juggernaut.Report.Data.job?/1`).

  Only tests that ran in a job count: an entry whose outcome is `:passed` or `:failed`.
  Entries a job selected but `:excluded` or `:skipped` did not run and are left out.

  For each test that ran: `jobs` (jobs it ran in), `kills` (mutants it killed, as the
  recorded killing test) and `total_ms` (its recorded durations summed over those jobs).
  Then two lists:

    * `never_kill` - tests that ran in jobs but killed nothing, costliest first;
    * `slow_killers` - killing tests by their mean duration in the jobs they killed in.

  There is no "sole killer" list: jobs stop at the first failure (`max_failures: 1`),
  so a run never measures whether another test would also have killed a mutant.

  Reused results ran in another run, so they are counted apart (`reused`) and not here.
  """

  alias Juggernaut.Report.Data
  alias Juggernaut.Run
  alias Juggernaut.View

  @ran [:passed, :failed]

  @doc "The test effectiveness of `run`."
  @spec build(Run.t()) :: map()
  def build(%Run{} = run) do
    jobs = for m <- run.mutants, r = View.result(run, m), Data.job?(r), do: {m, r}
    tests = jobs |> Enum.reduce(%{}, &add_job/2) |> Map.values() |> Enum.map(&finish/1)

    %{
      basis: "measured by this run's mutant jobs; reused results excluded",
      jobs: length(jobs),
      reused: Enum.count(run.mutants, &(not is_nil(View.result(run, &1).reused_from))),
      tests: Enum.sort_by(tests, &{-&1.total_ms, &1.id, &1.name}),
      never_kill:
        tests |> Enum.filter(&(&1.kills == 0)) |> Enum.sort_by(&{-&1.total_ms, &1.id, &1.name}),
      slow_killers:
        tests |> Enum.filter(&(&1.kills > 0)) |> Enum.sort_by(&{-&1.kill_mean_ms, &1.id, &1.name})
    }
  end

  defp add_job({mutant, result}, acc) do
    result.tests
    |> Enum.filter(&(&1.outcome in @ran))
    |> Enum.reduce(acc, fn test, acc ->
      killer? = not is_nil(result.killed_by) and key(result.killed_by) == key(test)
      entry = Map.get_lazy(acc, key(test), fn -> new_entry(test) end)
      Map.put(acc, key(test), record(entry, test, killer?, mutant.id))
    end)
  end

  # A test's id is only `file:line`: tests a `for` loop defines share it, so the name
  # tells them apart.
  defp key(test), do: {test.id, test.name}

  defp new_entry(test) do
    test
    |> Data.test_ref()
    |> Map.take([:id, :name, :file, :line])
    |> Map.merge(%{jobs: 0, kills: 0, total_ms: 0, kill_ms: 0, killed: []})
  end

  defp record(entry, test, killer?, mutant_id) do
    ms = test.duration_ms || 0

    %{entry | jobs: entry.jobs + 1, total_ms: entry.total_ms + ms}
    |> kill(killer?, ms, mutant_id)
  end

  defp kill(entry, false, _ms, _mutant_id), do: entry

  defp kill(entry, true, ms, mutant_id),
    do: %{
      entry
      | kills: entry.kills + 1,
        kill_ms: entry.kill_ms + ms,
        killed: [mutant_id | entry.killed]
    }

  defp finish(entry) do
    entry
    |> Map.put(:killed, Enum.sort(entry.killed))
    |> Map.put(:kill_mean_ms, mean(entry.kill_ms, entry.kills))
  end

  defp mean(_ms, 0), do: 0
  defp mean(ms, n), do: div(ms, n)
end
