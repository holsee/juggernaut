defmodule Juggernaut.View.StreamTest do
  use Juggernaut.UnitCase, async: true

  import Juggernaut.Golden

  alias Juggernaut.Fixtures
  alias Juggernaut.View.Stream, as: EventStream

  @opts [sources: Fixtures.sources(), test_files: Fixtures.test_files()]

  defp run, do: Fixtures.run(version: "0.0.0-test")

  defp stream(run, opts) do
    run
    |> Fixtures.events()
    |> Enum.map(fn {t_ms, event} -> EventStream.lines(event, run.id, t_ms, opts) end)
    |> IO.iodata_to_binary()
  end

  defp decoded(output) do
    output
    |> String.split("\n", trim: true)
    |> Enum.map(&Jason.decode!(&1, objects: :ordered_objects))
  end

  test "matches the golden stream" do
    assert_golden("stream.ndjson", stream(run(), Keyword.put(@opts, :report, true)))
  end

  test "every line is one compact object starting with v, event, run_id and t_ms" do
    output = stream(run(), @opts)
    assert String.ends_with?(output, "\n")

    for line <- String.split(output, "\n", trim: true) do
      refute line =~ ~r/\n|^\s|\s$/

      %Jason.OrderedObject{values: [{"v", 1}, {"event", _}, {"run_id", id}, {"t_ms", t} | _]} =
        Jason.decode!(line, objects: :ordered_objects)

      assert id == "20261123T150102Z-7f3a"
      assert is_integer(t) and t >= 0
    end
  end

  test "events come in run order, a survivor right after its mutant" do
    events = stream(run(), @opts) |> decoded() |> Enum.map(& &1["event"])
    assert hd(events) == "run_started"
    assert List.last(events) == "run_finished"
    assert Enum.count(events, &(&1 == "mutant")) == 5
    assert Enum.count(events, &(&1 == "survivor")) == 2

    survivor_at = Enum.find_index(events, &(&1 == "survivor"))
    assert Enum.at(events, survivor_at - 1) == "mutant"
    refute "report" in events
  end

  test "a mutant line has the documented keys" do
    [{_, {:mutant, mutant, result}}] =
      Enum.filter(
        Fixtures.events(run()),
        &match?({_, {:mutant, %{id: "Grant.check/2:boolean:91aa0e2"}, _}}, &1)
      )

    [line] = EventStream.objects({:mutant, mutant, result}, "r", 7, [])

    assert Jason.decode!(Jason.encode!(line)) == %{
             "v" => 1,
             "event" => "mutant",
             "run_id" => "r",
             "t_ms" => 7,
             "id" => "Grant.check/2:boolean:91aa0e2",
             "file" => "lib/demo/grant.ex",
             "line" => 44,
             "operator" => "boolean",
             "status" => "killed",
             "kill_kind" => "timeout",
             "test_lane" => "unit",
             "selection" => "file",
             "tests" => 1,
             "duration_ms" => 3020,
             "worker" => 2,
             "reused" => true,
             "verified" => false
           }
  end

  test "a timeout kill scored as survived also yields a survivor line" do
    {_, {:mutant, mutant, result}} =
      Enum.find(
        Fixtures.events(run()),
        &match?({_, {:mutant, %{id: "Grant.check/2:boolean:91aa0e2"}, _}}, &1)
      )

    [_mutant, survivor] =
      EventStream.objects({:mutant, mutant, result}, "r", 7, timeouts: :survived)

    assert survivor["survivor"]["status"] == :timeout
  end

  test "run_finished carries the verdict; with report the agent document follows" do
    [finished, report] =
      EventStream.objects({:run_finished, run()}, "20261123T150102Z-7f3a", 41_230, report: true)

    assert finished["event"] == "run_finished"
    assert finished["verdict"] == :incomplete
    assert finished["exit_code"] == 1
    assert finished["counts"]["mutants"] == 6
    assert finished["durations_ms"]["wall"] == 41_230
    assert report["event"] == "report"
    assert report["document"]["kind"] == "run"
  end

  test "run_finished names a harness error's category and retry, null without one" do
    [finished] = EventStream.objects({:run_finished, Fixtures.harness_run()}, "r", 0, [])

    assert finished["error"] |> Jason.encode!() |> Jason.decode!() == %{
             "category" => "control",
             "retry" => false,
             "message" => "1 mutant hit a harness error"
           }

    [finished] = EventStream.objects({:run_finished, run()}, "r", 0, [])
    assert finished |> Jason.encode!() |> Jason.decode!() |> Map.fetch!("error") == nil
  end

  test "a boot_lane line" do
    lane = %{mutants: 40, concurrency: 8, reason: "why"}
    [line] = EventStream.objects({:boot_lane, lane}, "r1", 7, @opts)

    assert Jason.decode!(Jason.encode!(line)) == %{
             "v" => 1,
             "event" => "boot_lane",
             "run_id" => "r1",
             "t_ms" => 7,
             "mutants" => 40,
             "concurrency" => 8,
             "reason" => "why"
           }
  end

  test "plan, worker and warning lines" do
    lines =
      stream(run(), @opts)
      |> decoded()
      |> Enum.filter(&(&1["event"] in ["plan", "worker", "warning"]))
      |> Enum.map(&Jason.decode!(Jason.encode!(&1)))

    assert %{"mutants" => 6, "by_file" => %{"lib/demo/client.ex" => 4}} =
             Enum.find(lines, &(&1["event"] == "plan"))

    assert %{"state" => "recycled", "reason" => "registered names drifted"} =
             Enum.find(lines, &(&1["event"] == "worker" and &1["state"] == "recycled"))

    assert %{"code" => "ignore_unused", "line" => 140} =
             Enum.find(lines, &(&1["event"] == "warning"))
  end
end
