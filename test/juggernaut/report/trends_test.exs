defmodule Juggernaut.Report.TrendsTest do
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Report.Trends
  alias Juggernaut.Store.History

  defp records,
    do:
      "test/fixtures/history/runs.ndjson"
      |> File.read!()
      |> History.parse()
      |> Map.fetch!(:records)

  test "one point per record, as recorded, marking the selected run" do
    [first | _] = points = Trends.runs(records(), "20261121T100000Z-0c03")

    assert length(points) == length(records())

    assert first == %{
             run_id: "20261120T090000Z-0a01",
             started_at: "2026-11-20T09:00:00.000Z",
             commit: "a71b730",
             dirty: false,
             lane: "release",
             verdict: "incomplete",
             score: 91.5,
             mutants: 205,
             wall_ms: 212_000,
             reused: 0,
             reused_ms: 0,
             selected: false
           }

    assert [%{run_id: "20261121T100000Z-0c03", reused: 40, reused_ms: 61_000}] =
             Enum.filter(points, & &1.selected)
  end

  test "a missing or mistyped field is nil" do
    [point] =
      Trends.runs(
        [
          %{
            "run_id" => 7,
            "score" => "high",
            "counts" => [],
            "dirty" => "yes",
            "reused" => %{"results" => 2}
          }
        ],
        "x"
      )

    assert %{
             run_id: nil,
             score: nil,
             mutants: nil,
             wall_ms: nil,
             reused: 2,
             reused_ms: nil,
             dirty: false
           } =
             point
  end

  test "phase clocks per record, names in run order then unknown ones" do
    history =
      Trends.phases([
        %{
          "run_id" => "a",
          "commit" => "c1",
          "lane" => "gate",
          "phases" => [
            %{"name" => "mutants", "ms" => 5},
            %{"name" => "zeta", "ms" => 1},
            %{"name" => "config", "ms" => 2}
          ]
        },
        %{"run_id" => "b", "phases" => [%{"name" => "plan", "ms" => "slow"}, %{"bad" => true}]},
        %{"run_id" => "c", "phases" => nil}
      ])

    assert history.names == ["config", "mutants", "zeta"]

    assert history.runs == [
             %{
               run_id: "a",
               commit: "c1",
               lane: "gate",
               phases: %{"mutants" => 5, "zeta" => 1, "config" => 2}
             },
             %{run_id: "b", commit: nil, lane: nil, phases: %{}},
             %{run_id: "c", commit: nil, lane: nil, phases: %{}}
           ]
  end
end
