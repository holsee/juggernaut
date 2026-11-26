defmodule Juggernaut.View.HistoryTest do
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Store.History, as: Store
  alias Juggernaut.View.History

  @history "test/fixtures/history/runs.ndjson" |> File.read!() |> Store.parse()

  defp text(filters \\ []),
    do: :human |> History.render(@history, filters) |> IO.iodata_to_binary()

  defp json(filters),
    do: :json |> History.render(@history, filters) |> IO.iodata_to_binary() |> Jason.decode!()

  test "the fixture history has four readable runs and two skipped lines" do
    assert length(@history.records) == 4

    assert @history.skipped == [
             %{line: 2, reason: "unknown format 2"},
             %{line: 4, reason: "invalid JSON"}
           ]
  end

  describe "human" do
    test "one row per run, newest first, with the recorded wall time and labelled reuse" do
      output = text()
      assert output =~ "Runs (4 of 4, newest first; * = uncommitted changes)\n"
      [_title, header | rows] = String.split(output, "\n")

      assert header =~
               ~r/^RUN\s+STARTED\s+ACTOR\s+LANE\s+SCOPE\s+COMMIT\s+MUTANTS\s+SCORE\s+VERDICT\s+WALL\s+REUSED$/

      assert Enum.take(rows, 4) |> Enum.map(&hd(String.split(&1))) ==
               ~w(20261123T120000Z-0e05 20261122T110000Z-0d04 20261121T100000Z-0c03 20261120T090000Z-0a01)

      assert Enum.at(rows, 0) =~ ~r/inner\s+changed\s+-\s+-\s+-\s+-\s+8.4 s\s+-$/

      assert Enum.at(rows, 1) =~
               ~r/agent:builder-3\s+gate\s+changed\s+84d4297\*\s+120\s+97.4%\s+incomplete\s+41.2 s\s+100 \(2 min 31 s recorded\)$/

      assert Enum.at(rows, 3) =~
               ~r/2026-11-20 09:00\s+-\s+release\s+changed\s+a71b730\s+205\s+91.5%/
    end

    test "trends run oldest to newest as sparklines with the first and last value" do
      output = text()
      assert output =~ "Trends, oldest to newest (4 runs)\n"
      assert output =~ "  score    ▁▆█   91.5% → 97.4%\n"
      assert output =~ "  mutants  █▁▁   205 → 120\n"
      assert output =~ "  wall     █▄▂▁  3 min 32 s → 8.4 s\n"
      assert output =~ "  reused   ▁▄█   0 → 100\n"
    end

    test "lists skipped history lines with their reason" do
      assert text() =~
               "Skipped 2 history lines: line 2 (unknown format 2); line 4 (invalid JSON)\n"
    end

    test "filters by lane and date, and names the runs a limit hides" do
      gate = text(lane: :gate)
      assert gate =~ "Runs (2 of 2"
      refute gate =~ "release"

      since = text(since: ~D[2026-11-22])
      assert since =~ "Runs (2 of 2"
      refute since =~ "0c03"

      limited = text(limit: 1, lane: :gate, since: ~D[2026-11-21])
      assert limited =~ "Runs (1 of 2"
      refute limited =~ "Trends"

      assert limited =~
               "1 older run not shown, see `mix juggernaut.history --limit 2 --lane gate --since 2026-11-21`"

      assert text(lane: :release, since: ~D[2026-12-01]) =~ "No runs recorded that match.\n"
    end
  end

  describe "json" do
    test "records newest first with wall_ms, trends oldest first, skipped lines" do
      doc = json(limit: 3)
      assert {doc["format"], doc["kind"]} == {1, "history"}
      assert {doc["total"], doc["shown"], doc["more"]} == {4, 3, 1}
      assert doc["next"] == "mix juggernaut.history --limit 4"

      assert Enum.map(doc["runs"], & &1["run_id"]) ==
               ~w(20261123T120000Z-0e05 20261122T110000Z-0d04 20261121T100000Z-0c03)

      assert hd(doc["runs"])["wall_ms"] == 8_400
      assert doc["trends"]["score"] == [96.0, 97.4, nil]
      assert doc["trends"]["reused"] == [40, 100, nil]

      assert doc["skipped"] == [
               %{"line" => 2, "reason" => "unknown format 2"},
               %{"line" => 4, "reason" => "invalid JSON"}
             ]
    end
  end

  describe "a readable line with missing or odd fields" do
    @odd %{
      records: [
        %{"format" => 1, "run_id" => "bare"},
        %{
          "format" => 1,
          "run_id" => "odd",
          "started_at" => 7,
          "actor" => %{},
          "commit" => 42,
          "dirty" => true,
          "score" => 5,
          "counts" => [1],
          "reused" => %{"results" => "many", "recorded_ms" => 3}
        }
      ],
      skipped: []
    }

    test "is shown with dashes, never stopping the listing" do
      output = :human |> History.render(@odd, []) |> IO.iodata_to_binary()
      assert output =~ "Runs (2 of 2, newest first"
      assert output =~ ~r/^odd( +-){10}$/m
      assert output =~ ~r/^bare( +-){10}$/m
      assert output =~ "  score        -\n"
    end

    test "has null trends in json" do
      doc = :json |> History.render(@odd, []) |> IO.iodata_to_binary() |> Jason.decode!()
      assert Enum.map(doc["runs"], & &1["run_id"]) == ["odd", "bare"]
      assert doc["trends"]["score"] == [nil, nil]
      assert Enum.map(doc["runs"], & &1["wall_ms"]) == [nil, nil]
    end
  end

  test "sparkline/1 scales to the range, draws equal values at mid height and gaps as spaces" do
    assert History.sparkline([0, 7, 3.5]) == "▁█▅"
    assert History.sparkline([5, 5]) == "▄▄"
    assert History.sparkline([nil, 1, nil]) == " ▄ "
    assert History.sparkline([]) == ""
  end

  test "wall_ms/1 is nil without both timestamps" do
    assert History.wall_ms(%{"started_at" => "2026-11-20T09:00:00Z", "finished_at" => nil}) == nil
    assert History.wall_ms(%{"started_at" => 5, "finished_at" => %{}}) == nil

    assert History.wall_ms(%{
             "started_at" => "2026-11-20T09:00:00Z",
             "finished_at" => "2026-11-20T09:00:01.5Z"
           }) == 1_500
  end
end
