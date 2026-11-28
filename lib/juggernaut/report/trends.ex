defmodule Juggernaut.Report.Trends do
  @moduledoc """
  Trends over the recorded history (design notes §7.2, §11): one point per history record,
  oldest first, as recorded. A field that is missing or of the wrong type is `nil` (shown
  as a gap), so one odd record never stops the page, as in `mix juggernaut.history`.
  """

  alias Juggernaut.View.History

  @doc """
  One point per record: id, start, commit, dirty, lane, verdict, score, mutants, wall
  time (`finished_at` - `started_at`), results reused and their recorded time, and
  whether it is the run the page shows (`selected_id`).
  """
  @spec runs([map()], String.t()) :: [map()]
  def runs(records, selected_id) do
    Enum.map(records, fn record ->
      %{
        run_id: text(record["run_id"]),
        started_at: text(record["started_at"]),
        commit: text(record["commit"]),
        dirty: record["dirty"] == true,
        lane: text(record["lane"]),
        verdict: text(record["verdict"]),
        score: number(dig(record, ["score", "run"])),
        mutants: number(dig(record, ["counts", "mutants"])),
        wall_ms: History.wall_ms(record),
        reused: number(dig(record, ["reused", "results"])),
        reused_ms: number(dig(record, ["reused", "recorded_ms"])),
        selected: record["run_id"] == selected_id
      }
    end)
  end

  @doc """
  The phase clocks of each record, oldest first: `%{run_id, commit, phases: %{name => ms}}`
  with the phase names in run order (`names`) across all records.
  """
  @spec phases([map()]) :: %{names: [String.t()], runs: [map()]}
  def phases(records) do
    runs =
      Enum.map(records, fn record ->
        %{
          run_id: text(record["run_id"]),
          commit: text(record["commit"]),
          lane: text(record["lane"]),
          phases: phase_map(record["phases"])
        }
      end)

    %{names: names(runs), runs: runs}
  end

  defp phase_map(phases) when is_list(phases) do
    for %{"name" => name, "ms" => ms} <- phases,
        is_binary(name) and is_integer(ms),
        into: %{},
        do: {name, ms}
  end

  defp phase_map(_phases), do: %{}

  defp names(runs) do
    known = Enum.map(Juggernaut.Phase.names(), &Atom.to_string/1)
    seen = runs |> Enum.flat_map(&Map.keys(&1.phases)) |> Enum.uniq()
    Enum.filter(known, &(&1 in seen)) ++ Enum.sort(seen -- known)
  end

  defp dig(value, []), do: value
  defp dig(%{} = map, [key | rest]), do: dig(Map.get(map, key), rest)
  defp dig(_value, _keys), do: nil

  defp number(value) when is_number(value), do: value
  defp number(_value), do: nil

  defp text(value) when is_binary(value), do: value
  defp text(_value), do: nil
end
