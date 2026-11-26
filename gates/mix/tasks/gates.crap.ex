defmodule Mix.Tasks.Gates.Crap do
  @shortdoc "CRAP gate: fails above the maximum, reports what is above the ideal"

  @moduledoc """
  Scores every function in `lib` and `gates` against the coverage exported by
  `mix test --cover --export-coverage default`.

  A function scoring above the maximum (12) fails the gate; one above the ideal (4) is
  reported. A path with no source files, or missing coverage data, fails rather than passes.

  Ported from notbot's gate of the same name.
  """

  use Mix.Task

  alias Juggernaut.Gates.CrapVerdict

  @coverdata "cover/default.coverdata"
  @paths ["lib", "gates"]
  @max_score 12
  @ideal 4

  @impl Mix.Task
  def run(_argv) do
    rows = Enum.flat_map(@paths, &report!/1)
    verdict = CrapVerdict.decide(rows, @max_score, @ideal)
    report_ideal(verdict, @ideal, length(rows))
    fail_on_scores(verdict, @max_score)
  end

  defp report!(path) do
    File.cwd!()
    |> ExCrap.project_report(Path.expand(@coverdata), source_path: path)
    |> rows!(path)
  end

  defp rows!({:ok, rows}, _path), do: rows
  defp rows!(other, path), do: Mix.raise("CRAP: could not score #{path}: #{inspect(other)}")

  defp report_ideal(verdict, ideal, total) do
    Mix.shell().info(
      "CRAP: #{length(verdict.above_ideal)} of #{total} functions score above the ideal of #{ideal}"
    )

    Enum.each(verdict.above_ideal, &Mix.shell().info("  #{CrapVerdict.describe(&1)}"))
  end

  defp fail_on_scores(%{failures: []}, _max), do: :ok

  defp fail_on_scores(%{failures: failures}, max) do
    lines = Enum.map_join(failures, "\n", &("  " <> CrapVerdict.describe(&1)))
    Mix.raise("CRAP gate failed: #{length(failures)} functions above #{max}\n#{lines}")
  end
end
