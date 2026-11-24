defmodule Juggernaut.View.AgentTest do
  use ExUnit.Case, async: true

  import Juggernaut.Golden

  alias Juggernaut.Fixtures
  alias Juggernaut.Mutant
  alias Juggernaut.Result
  alias Juggernaut.View.Agent

  @opts [sources: Fixtures.sources(), test_files: Fixtures.test_files()]

  defp run(opts \\ []), do: Fixtures.run(Keyword.merge([version: "0.0.0-test"], opts))

  defp decode(iodata),
    do: iodata |> IO.iodata_to_binary() |> Jason.decode!(objects: :ordered_objects)

  defp keys(%Jason.OrderedObject{values: values}), do: Enum.map(values, &elem(&1, 0))

  test "matches the golden document" do
    output = Agent.render(run(), @opts) |> IO.iodata_to_binary()
    assert_golden("agent.json", Jason.Formatter.pretty_print(output) <> "\n")
  end

  test "is one compact line" do
    output = Agent.render(run(), @opts) |> IO.iodata_to_binary()
    assert [_line, ""] = String.split(output, "\n")
  end

  test "keys keep the documented order" do
    doc = decode(Agent.render(run(), @opts))
    assert keys(doc) == ["format", "kind", "summary", "survivors", "page"]

    assert keys(doc["summary"]) == [
             "run_id",
             "verdict",
             "exit_code",
             "advisory",
             "lane",
             "scope",
             "commit",
             "dirty",
             "counts",
             "kill_kinds",
             "score",
             "thresholds",
             "failures",
             "new_ignores",
             "triage_claims",
             "durations_ms",
             "reused"
           ]

    assert keys(doc["summary"]["counts"]) ==
             ~w(mutants killed survived no_coverage timeout ignored equivalent compile_error harness_error pending reused)

    assert keys(doc["summary"]["durations_ms"]["phases"]) ==
             ~w(config plan compile pool_boot probe mutants report)

    assert keys(hd(doc["survivors"])) == [
             "id",
             "status",
             "core",
             "file",
             "line",
             "column",
             "function",
             "operator",
             "variant",
             "diff",
             "excerpt",
             "selection",
             "tests_ran",
             "nearest_miss",
             "suggested_test_file",
             "verify"
           ]
  end

  test "a survivor carries the tests that ran, the nearest miss and how to verify" do
    [survivor | _] = Jason.decode!(IO.iodata_to_binary(Agent.render(run(), @opts)))["survivors"]

    assert survivor["tests_ran"] == [
             %{
               "id" => "test/demo/client_test.exs:88",
               "name" => "test case at line 88",
               "ms" => 14,
               "passed" => true
             }
           ]

    assert survivor["nearest_miss"] == %{
             "test" => "test/demo/client_test.exs:88",
             "site_hits" => 3
           }

    assert survivor["suggested_test_file"] == "test/demo/client_test.exs"
    assert survivor["verify"] == "mix juggernaut.check 0a91c3e --format agent"
    assert survivor["excerpt"]["start_line"] == 104
    assert survivor["function"] == "Demo.Client.backoff/1"
  end

  test "a page never hides survivors silently" do
    doc =
      Jason.decode!(IO.iodata_to_binary(Agent.render(run(), Keyword.put(@opts, :per_page, 1))))

    assert length(doc["survivors"]) == 1

    assert doc["page"] == %{
             "page" => 1,
             "per_page" => 1,
             "total" => 2,
             "more" => 1,
             "next" =>
               "mix juggernaut.survivors --run 20261123T150102Z-7f3a --page 2 --per-page 1 --format agent"
           }

    last = Jason.decode!(IO.iodata_to_binary(Agent.render(run(), page: 2, per_page: 1)))
    assert [%{"status" => "no_coverage", "tests_ran" => []}] = last["survivors"]
    assert last["page"]["more"] == 0
    assert last["page"]["next"] == nil
  end

  test "timeouts scored as survived are listed with status timeout" do
    doc = Jason.decode!(IO.iodata_to_binary(Agent.render(run(), timeouts: :survived)))
    assert [%{"status" => "timeout", "core" => true} | _] = doc["survivors"]
    assert doc["page"]["total"] == 3
  end

  test "invalid UTF-8 in a diff or test name is replaced, not fatal" do
    run = run()
    [%Mutant{} = mutant | _] = run.mutants
    bad = %Mutant{mutant | diff: <<"-a\n+", 255, "\n">>}
    result = %Result{mutant_id: mutant.id, status: :survived}
    run = %{run | mutants: [bad], results: %{mutant.id => result}}

    doc = Jason.decode!(IO.iodata_to_binary(Agent.render(run, [])))
    assert hd(doc["survivors"])["diff"] == "-a\n+�\n"
    assert hd(doc["survivors"])["excerpt"] == nil
  end

  test "a run without a summary still renders, with a null verdict" do
    doc = Jason.decode!(IO.iodata_to_binary(Agent.render(run(summary: nil), [])))
    assert doc["summary"]["verdict"] == nil
    assert doc["summary"]["counts"]["mutants"] == 0
    assert doc["summary"]["reused"]["basis"] == "recorded durations of the reused results"
  end
end
