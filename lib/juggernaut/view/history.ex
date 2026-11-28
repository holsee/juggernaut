defmodule Juggernaut.View.History do
  @moduledoc """
  The run history (`mix juggernaut.history`, design notes §3, §7.2): one row per recorded
  run, newest first, then trends over the runs shown, oldest to newest, as sparklines of
  the score, the mutant count, the wall time and the results reused.

  It reads the records of `Juggernaut.Store.History.read/1` (string-keyed maps). A run's
  wall time is its `finished_at` minus its `started_at`, as recorded. Reused results are
  shown with the run time recorded for them, labelled as recorded. Lines the history
  reader skipped are listed with their reason, and a field of a readable line that is
  missing or not of the expected type is shown as "-" (and `null` in trends): one odd
  line never stops the listing. Nothing is cut silently: when the limit hides older runs
  the output says how many and how to see them.

  The JSON document is `{"format": 1, "kind": "history", "total", "shown", "more",
  "next", "runs", "trends", "skipped"}`; each run is its history record (keys sorted)
  plus `wall_ms`, and each trend lists one value per shown run, oldest first.
  """

  alias Juggernaut.View
  alias Juggernaut.View.JSON

  @bars ~w(▁ ▂ ▃ ▄ ▅ ▆ ▇ █)
  @trends ["score", "mutants", "wall", "reused"]

  @type filters :: [limit: pos_integer(), lane: atom() | nil, since: Date.t() | nil]
  @type history :: %{records: [map()], skipped: [%{line: pos_integer(), reason: String.t()}]}

  @doc """
  The records matching `filters` (`lane`, `since` date), newest first, at most `limit`;
  with the number matched and the number left out.
  """
  @spec select([map()], keyword()) :: %{
          runs: [map()],
          total: non_neg_integer(),
          more: non_neg_integer()
        }
  def select(records, filters) do
    lane = filters[:lane] && Atom.to_string(filters[:lane])
    since = filters[:since] && Date.to_iso8601(filters[:since])

    matched =
      records
      |> Enum.filter(
        &((is_nil(lane) or &1["lane"] == lane) and (is_nil(since) or date(&1) >= since))
      )
      |> Enum.reverse()

    runs = Enum.take(matched, Keyword.get(filters, :limit, 20))
    %{runs: runs, total: length(matched), more: length(matched) - length(runs)}
  end

  defp date(record), do: String.slice(text(record, "started_at") || "", 0, 10)

  @doc "The history in `format` (`:human` or `:json`)."
  @spec render(:human | :json, history(), keyword()) :: iodata()
  def render(format, %{records: records, skipped: skipped}, filters) do
    selected = select(records, filters)
    next = if selected.more > 0, do: next_command(selected.total, filters)
    do_render(format, selected, skipped, next)
  end

  defp next_command(total, filters) do
    lane = if filters[:lane], do: " --lane #{filters[:lane]}", else: ""
    since = if filters[:since], do: " --since #{filters[:since]}", else: ""
    "mix juggernaut.history --limit #{total}#{lane}#{since}"
  end

  defp do_render(:json, selected, skipped, next) do
    chronological = Enum.reverse(selected.runs)

    doc =
      JSON.object([
        {"format", 1},
        {"kind", "history"},
        {"total", selected.total},
        {"shown", length(selected.runs)},
        {"more", selected.more},
        {"next", next},
        {"runs", Enum.map(selected.runs, &json_run/1)},
        {"trends",
         JSON.object(Enum.map(@trends, &{&1, Enum.map(chronological, fn r -> metric(r, &1) end)}))},
        {"skipped", Enum.map(skipped, &JSON.object([{"line", &1.line}, {"reason", &1.reason}]))}
      ])

    [JSON.encode!(doc), ?\n]
  end

  defp do_render(:human, selected, skipped, next) do
    [
      table(selected),
      trends(Enum.reverse(selected.runs)),
      more(selected, next),
      skipped_lines(skipped)
    ]
  end

  defp json_run(record),
    do: record |> Map.put("wall_ms", wall_ms(record)) |> Enum.sort() |> JSON.object()

  @doc "A run's recorded wall time in milliseconds (`finished_at` - `started_at`), or `nil`."
  @spec wall_ms(map()) :: non_neg_integer() | nil
  def wall_ms(record) do
    with {:ok, started, _} <- DateTime.from_iso8601(text(record, "started_at") || ""),
         {:ok, finished, _} <- DateTime.from_iso8601(text(record, "finished_at") || "") do
      max(DateTime.diff(finished, started, :millisecond), 0)
    else
      _ -> nil
    end
  end

  defp metric(record, "score"), do: number(dig(record, ["score", "run"]))
  defp metric(record, "mutants"), do: number(dig(record, ["counts", "mutants"]))
  defp metric(record, "wall"), do: wall_ms(record)
  defp metric(record, "reused"), do: number(dig(record, ["reused", "results"]))

  # A record field that is not of the expected type reads as missing (shown as "-"), so
  # a line the reader accepted never stops the listing.
  defp dig(value, []), do: value
  defp dig(%{} = map, [key | rest]), do: dig(Map.get(map, key), rest)
  defp dig(_value, _keys), do: nil

  defp number(value) when is_number(value), do: value
  defp number(_value), do: nil

  defp text(record, key) do
    case record[key] do
      value when is_binary(value) -> value
      _ -> nil
    end
  end

  @headings ~w(RUN STARTED ACTOR LANE SCOPE COMMIT MUTANTS SCORE VERDICT WALL REUSED)

  defp table(%{runs: []}), do: "No runs recorded that match.\n"

  defp table(%{runs: runs, total: total}) do
    lines = View.columns([@headings | Enum.map(runs, &row/1)])

    [
      "Runs (#{length(runs)} of #{total}, newest first; * = uncommitted changes)\n",
      Enum.map(lines, &[&1, ?\n])
    ]
  end

  defp row(record) do
    [
      record["run_id"],
      started(text(record, "started_at")),
      dash(text(record, "actor")),
      dash(text(record, "lane")),
      dash(text(record, "scope")),
      commit(record),
      record |> metric("mutants") |> dash(),
      View.percent(metric(record, "score")),
      dash(text(record, "verdict")),
      wall(wall_ms(record)),
      reused(record["reused"])
    ]
  end

  defp started(nil), do: "-"
  defp started(at), do: at |> String.slice(0, 16) |> String.replace("T", " ")

  defp commit(%{"commit" => commit, "dirty" => true}) when is_binary(commit),
    do: String.slice(commit, 0, 7) <> "*"

  defp commit(%{"commit" => commit}) when is_binary(commit), do: String.slice(commit, 0, 7)
  defp commit(_record), do: "-"

  defp dash(nil), do: "-"
  defp dash(value), do: to_string(value)

  defp wall(nil), do: "-"
  defp wall(ms), do: View.duration(ms)

  defp reused(%{"results" => n, "recorded_ms" => ms})
       when is_integer(n) and n > 0 and is_integer(ms) and ms >= 0,
       do: "#{n} (#{View.duration(ms)} recorded)"

  defp reused(_reused), do: "-"

  defp trends(runs) when length(runs) < 2, do: []

  defp trends(runs) do
    lines =
      Enum.map(@trends, fn name ->
        values = Enum.map(runs, &metric(&1, name))
        known = Enum.reject(values, &is_nil/1)

        ends =
          if known == [],
            do: "-",
            else: "#{show(name, hd(known))} → #{show(name, List.last(known))}"

        "  #{String.pad_trailing(name, 8)} #{sparkline(values)}  #{ends}\n"
      end)

    ["\nTrends, oldest to newest (#{length(runs)} runs)\n", lines]
  end

  defp show("score", value), do: View.percent(value)
  defp show("wall", value), do: View.duration(value)
  defp show(_name, value), do: to_string(value)

  @doc """
  A sparkline of `values` (numbers, `nil` for a gap shown as a space), scaled from the
  smallest to the largest; equal values are drawn at mid height.
  """
  @spec sparkline([number() | nil]) :: String.t()
  def sparkline(values) do
    known = Enum.reject(values, &is_nil/1)
    {low, high} = if known == [], do: {0, 0}, else: Enum.min_max(known)
    Enum.map_join(values, &bar(&1, low, high))
  end

  defp bar(nil, _low, _high), do: " "
  defp bar(_value, same, same), do: Enum.at(@bars, 3)
  defp bar(value, low, high), do: Enum.at(@bars, round((value - low) / (high - low) * 7))

  defp more(%{more: 0}, _next), do: []

  defp more(%{more: more}, next),
    do: "\n#{View.count(more, "older run", "older runs")} not shown, see `#{next}`\n"

  defp skipped_lines([]), do: []

  defp skipped_lines(skipped) do
    lines = Enum.map_join(skipped, "; ", &"line #{&1.line} (#{&1.reason})")
    "\nSkipped #{View.count(length(skipped), "history line", "history lines")}: #{lines}\n"
  end
end
