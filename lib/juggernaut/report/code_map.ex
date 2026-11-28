defmodule Juggernaut.Report.CodeMap do
  @moduledoc """
  The code map's data (design notes §11): the run's files, each with its functions, and
  for each the mutants counted by how they ended. `density` is the share of scored
  mutants listed as survivors (survived, not covered, or a timeout scored as survived),
  `nil` when nothing there was scored; the page colours by it. A file's `score` is the
  one its run recorded (`nil` when the summary has none).

  Files are ordered core first, then by density (highest first) and path; functions by
  their first mutated line.
  """

  alias Juggernaut.Mutant
  alias Juggernaut.Run
  alias Juggernaut.View

  @doc "The files of `run` with their functions."
  @spec build(Run.t(), View.options()) :: [map()]
  def build(%Run{} = run, options) do
    scores = (run.summary && run.summary.score[:files]) || %{}

    run.mutants
    |> Enum.map(&{&1, outcome(run, &1, options)})
    |> Enum.group_by(fn {mutant, _} -> mutant.file end)
    |> Enum.map(fn {file, entries} -> file(file, entries, Map.get(scores, file)) end)
    |> Enum.sort_by(&{not &1.core, -(&1.density || -1), &1.file})
  end

  @doc """
  How a mutant counts on the map: `:survivor`, `:killed`, or `:unscored` (ignored,
  equivalent, pending, compile or harness errors).
  """
  @spec outcome(Run.t(), Mutant.t(), View.options()) :: :survivor | :killed | :unscored
  def outcome(run, mutant, options) do
    result = View.result(run, mutant)

    cond do
      View.survivor_status(result, options.timeouts) -> :survivor
      result.status == :killed -> :killed
      true -> :unscored
    end
  end

  defp file(file, entries, score) do
    functions =
      entries
      |> Enum.group_by(fn {mutant, _} -> Mutant.mfa(mutant) end)
      |> Enum.map(fn {mfa, fn_entries} -> function(mfa, fn_entries) end)
      |> Enum.sort_by(&{&1.line, &1.function})

    entries
    |> counts()
    |> Map.merge(%{
      file: file,
      core: Enum.any?(entries, fn {mutant, _} -> mutant.core? end),
      score: score,
      functions: functions
    })
  end

  defp function(mfa, entries) do
    entries
    |> counts()
    |> Map.merge(%{
      function: mfa,
      line: entries |> Enum.map(fn {mutant, _} -> Mutant.line(mutant) end) |> Enum.min(),
      core: Enum.any?(entries, fn {mutant, _} -> mutant.core? end),
      mutants: Enum.map(entries, fn {mutant, _} -> View.hash(mutant.id) end)
    })
  end

  defp counts(entries) do
    freq = Enum.frequencies_by(entries, &elem(&1, 1))
    survivors = Map.get(freq, :survivor, 0)
    killed = Map.get(freq, :killed, 0)

    %{
      total: length(entries),
      killed: killed,
      survivors: survivors,
      unscored: Map.get(freq, :unscored, 0),
      density: density(survivors, survivors + killed)
    }
  end

  defp density(_survivors, 0), do: nil
  defp density(survivors, scored), do: Float.round(survivors / scored, 4)
end
