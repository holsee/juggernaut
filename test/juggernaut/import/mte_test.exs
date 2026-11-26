defmodule Juggernaut.Import.MTETest do
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Error
  alias Juggernaut.Fixtures
  alias Juggernaut.Import.MTE
  alias Juggernaut.View

  @report "test/fixtures/mte/notbot-mutare.json"

  defp report(mutants) do
    %{
      "schemaVersion" => "1.0",
      "thresholds" => %{"high" => 80, "low" => 60},
      "files" => %{"lib/a.ex" => %{"language" => "elixir", "source" => "", "mutants" => mutants}}
    }
  end

  defp mutant(status, extra \\ %{}) do
    Map.merge(
      %{
        "id" => "7",
        "mutatorName" => "integer",
        "status" => status,
        "replacement" => "0",
        "duration" => 12,
        "location" => %{
          "start" => %{"line" => 3, "column" => 5},
          "end" => %{"line" => 3, "column" => 6}
        }
      },
      extra
    )
  end

  test "reads notbot's Mutare report: every mutant, statuses mapped, ids marked run-local" do
    assert {:ok, side} = MTE.read(@report)
    assert side.kind == :report
    assert side.label == @report
    assert length(side.entries) == 205

    assert Enum.frequencies_by(side.entries, & &1.status) == %{
             killed: 200,
             survived: 1,
             no_coverage: 1,
             ignored: 3
           }

    entry = Enum.find(side.entries, &(&1.id == "#100"))

    assert %{
             file: "lib/notbot/brain/reviews.ex",
             line: 130,
             column: 9,
             end: {130, 12},
             operator: "atom",
             replacement: "mutare:",
             duration_ms: 1606,
             key: nil,
             doubt?: false
           } =
             entry
  end

  test "maps every schema status, timeouts as timeout kills and reasoned kills as in doubt" do
    mutants =
      for {status, i} <-
            Enum.with_index(
              ~w(Killed Timeout Survived NoCoverage Ignored CompileError RuntimeError)
            ),
          do: mutant(status, %{"id" => "#{i}"})

    doubtful =
      mutant("Killed", %{"id" => "d", "statusReason" => "partition failed", "duration" => 2.6})

    {:ok, side} = MTE.side(report(mutants ++ [doubtful]), "r.json")

    assert Enum.map(side.entries, &{&1.status, &1.kill_kind}) == [
             {:killed, nil},
             {:killed, :timeout},
             {:survived, nil},
             {:no_coverage, nil},
             {:ignored, nil},
             {:compile_error, nil},
             {:harness_error, nil},
             {:killed, nil}
           ]

    assert List.last(side.entries).doubt?
    assert List.last(side.entries).duration_ms == 3
    refute Enum.any?(Enum.drop(side.entries, -1), & &1.doubt?)
  end

  test "refuses a report with Pending mutants unless allowed" do
    data = report([mutant("Killed"), mutant("Pending", %{"id" => "8"})])
    assert {:error, %Error{type: :usage, message: message}} = MTE.side(data, "r.json")

    assert message ==
             "r.json has 1 Pending mutants (written before its run finished); pass --allow-pending to compare it anyway"

    assert {:ok, %{entries: [_, %{status: :pending}]}} =
             MTE.side(data, "r.json", allow_pending: true)
  end

  test "reads our own export" do
    json =
      :json
      |> View.render(Fixtures.run(), sources: Fixtures.sources())
      |> IO.iodata_to_binary()
      |> Jason.decode!()

    assert {:ok, side} = MTE.side(json, "ours.json", allow_pending: true)
    assert length(side.entries) == 6

    # A kill keeps its test lane, and is not in doubt; nothing else has a lane.
    lanes = side.entries |> Enum.filter(& &1.test_lane) |> Enum.map(&{&1.test_lane, &1.doubt?})
    assert Enum.sort(lanes) == [{:integration, false}, {:unit, false}]

    {:ok, mutare} = MTE.read("test/fixtures/mte/notbot-mutare.json")
    assert Enum.all?(mutare.entries, &(&1.test_lane == nil))
  end

  test "an unreadable or malformed report is a usage error naming it" do
    assert {:error, %Error{type: :usage, message: "cannot read missing.json: " <> _}} =
             MTE.read("missing.json")

    for {data, reason} <- [
          {%{}, "no schemaVersion"},
          {%{"schemaVersion" => "3"}, "unsupported schemaVersion \"3\""},
          {%{"schemaVersion" => "2", "files" => []}, "no files object"},
          {report([%{"id" => "1"}]),
           "lib/a.ex: mutant \"1\" lacks mutatorName or a known status"},
          {report([mutant("Bogus")]),
           "lib/a.ex: mutant \"7\" lacks mutatorName or a known status"},
          {report(["x"]), "lib/a.ex: a mutant is not an object with an id"},
          {put_in(report([])["files"]["lib/a.ex"]["mutants"], nil),
           "lib/a.ex: a mutant is not an object with an id"},
          {report([mutant("Killed", %{"id" => %{"x" => 1}})]),
           ~s(lib/a.ex: a mutant id is not a string: %{"x" => 1})},
          {report([mutant("Killed", %{"replacement" => 5})]),
           "lib/a.ex: a mutant replacement is not a string: 5"},
          {report([mutant("Killed", %{"location" => nil})]),
           "lib/a.ex: a mutant has no location"},
          {report([
             mutant("Killed", %{"location" => %{"start" => %{"line" => 1}, "end" => %{}}})
           ]), "lib/a.ex: a mutant location has no line and column"}
        ] do
      assert {:error, %Error{type: :usage, message: message}} = MTE.side(data, "r.json")
      assert message == "r.json is not a readable mutation-testing-elements report: " <> reason
    end
  end

  test "a missing or negative duration counts as zero" do
    {:ok, side} =
      MTE.side(
        report([
          mutant("Killed", %{"duration" => -1}),
          mutant("Survived", %{"id" => "9"}) |> Map.delete("duration")
        ]),
        "r"
      )

    assert Enum.map(side.entries, & &1.duration_ms) == [0, 0]
  end

  test "an integer id is read as text and a missing replacement as empty" do
    {:ok, side} =
      MTE.side(report([mutant("Killed", %{"id" => 12}) |> Map.delete("replacement")]), "r")

    assert [%{id: "#12", replacement: ""}] = side.entries
  end
end
