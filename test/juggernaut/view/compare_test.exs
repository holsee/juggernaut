defmodule Juggernaut.View.CompareTest do
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Compare
  alias Juggernaut.Fixtures
  alias Juggernaut.Import.MTE
  alias Juggernaut.View.Compare, as: View

  defp comparison,
    do: Compare.compare(Compare.side(Fixtures.run()), Compare.side(Fixtures.later_run()))

  defp text(format, c), do: format |> View.render(c) |> IO.iodata_to_binary()

  describe "human" do
    test "pairing, the blocking class first, then other changes and unpaired mutants" do
      output = text(:human, comparison())

      assert output =~
               "Compare A run 20261123T150102Z-7f3a (6 mutants) with B run 20261124T090000Z-0b0b (6 mutants)\n"

      assert output =~ "Paired 5 mutants by stable key; only in A: 1, only in B: 1\n"

      assert output =~
               "BLOCKING: killed in A, not killed in B, on core (1)\n  Grant.check/2:relational:4be1c09  lib/demo/grant.ex:41  killed (assertion) → survived  core\n"

      assert output =~
               "Other status changes (1)\n  Client.backoff/1:integer:0a91c3e  lib/demo/client.ex:106  survived → killed (exception)\n"

      assert output =~
               "Only in A (1)\n  Client.retry/2:integer:77ab012  lib/demo/client.ex:122:5  integer  pending\n"

      assert output =~ "Only in B (1)\n  Client.backoff/1:integer:9999999"
    end

    test "kills whose test lane changed, and the integration-only kills of each side" do
      output = text(:human, comparison())

      assert output =~
               "Test lane changes: killed on both sides, by a different lane (1)\n" <>
                 "  Grant.check/2:boolean:91aa0e2  lib/demo/grant.ex:44  killed by a unit test " <>
                 "→ killed only by integration tests  core\n"

      assert output =~ ~r/  killed only by integration\s+1\s+1\s+0\n/

      markdown = text(:markdown, comparison())

      assert markdown =~
               "| `Grant.check/2:boolean:91aa0e2` | `lib/demo/grant.ex:44` | killed by a unit test " <>
                 "| killed only by integration tests |\n"

      json = Jason.decode!(text(:json, comparison()))
      assert json["a"]["integration_only"] == 1 and json["b"]["integration_only"] == 1
      assert [%{"to" => "integration", "core" => true, "a" => a, "b" => b}] = json["lane_changes"]
      assert {a["test_lane"], b["test_lane"]} == {"unit", "integration"}

      # With no lane change and no integration-only kill, neither is shown.
      plain =
        Compare.compare(
          Compare.side(Fixtures.run(results: %{})),
          Compare.side(Fixtures.run(results: %{}))
        )

      refute text(:human, plain) =~ "Test lane changes"
      refute text(:human, plain) =~ "killed only by integration"
      refute text(:markdown, plain) =~ "Test lane changes"
    end

    test "counts, both score formulas and the time each side took" do
      output = text(:human, comparison())
      assert output =~ ~r/  mutants\s+6\s+6\s+0\n/
      assert output =~ ~r/  pending\s+1\s+0\s+-1\n/

      assert output =~
               ~r/  stryker\s+50.0%\s+40.0%\s+-10.0\s+Stryker: killed \/ \(killed \+ survived \+ no coverage\)/

      assert output =~
               ~r/  mutare\s+66.7%\s+50.0%\s+-16.7\s+Mutare: killed \/ \(killed \+ survived\); no coverage left out/

      assert output =~ ~r/  wall\s+41.2 s\s+20.0 s\s+-21.2 s\n/
      assert output =~ ~r/  sync\s+-\s+7 ms\s+-\n/

      assert output =~
               "per-mutant time recorded for the 2 pairs both sides ran (reused excluded): 49 ms → 37 ms (-12 ms)\n"

      assert output =~
               "largest changes (2 of 2 that changed):\n    Client.backoff/1:integer:0a91c3e  18 ms → 12 ms (-6 ms)\n"
    end

    test "names nothing when nothing changed, and a report side by its path" do
      run = Fixtures.run()
      same = text(:human, Compare.compare(Compare.side(run), Compare.side(run)))
      assert same =~ "BLOCKING: killed in A, not killed in B, on core (0)\n  none\n"
      assert same =~ "Other status changes (0)\n  none\n"
      refute same =~ "largest changes"

      {:ok, report} = MTE.read("test/fixtures/mte/notbot-mutare.json")
      output = text(:human, Compare.compare(report, Compare.side(run)))

      assert output =~
               "Compare A report test/fixtures/mte/notbot-mutare.json (205 mutants) with B run"

      assert output =~
               "Paired 0 mutants by file, location, operator family and replacement; only in A: 205, only in B: 6"

      assert output =~ ~r/  stryker\s+99.0%\s+50.0%\s+-49.0/
      assert output =~ ~r/  wall\s+-\s+41.2 s\s+-\n/
    end

    test "counts kills in doubt and shows a gain with a plus sign" do
      run = Fixtures.run()
      a = Compare.side(Fixtures.later_run())

      a = %{
        a
        | entries: Enum.map(a.entries, &%{&1 | doubt?: &1.status == :killed}),
          kind: :report
      }

      output = text(:human, Compare.compare(a, Compare.side(run)))
      assert output =~ "2 kills in A flagged in doubt"
      assert output =~ ~r/  stryker\s+40.0%\s+50.0%\s+\+10.0/
      assert output =~ "  in doubt"
    end
  end

  describe "timeouts scored as survived" do
    defp timed_out_comparison do
      run = Fixtures.run()
      id = "Grant.check/2:relational:4be1c09"
      b = %{run | results: Map.update!(run.results, id, &%{&1 | kill_kind: :timeout})}
      Compare.compare(Compare.side(run), Compare.side(b), timeouts: :survived)
    end

    test "human and markdown say so and show the timeout kill as scored" do
      output = text(:human, timed_out_comparison())

      assert output =~
               "Timeout kills are scored as survived (configuration: timeouts: :survived)\n"

      assert output =~
               "BLOCKING: killed in A, not killed in B, on core (1)\n  Grant.check/2:relational:4be1c09  lib/demo/grant.ex:41  killed (assertion) → killed (timeout), scored as survived  core\n"

      markdown = text(:markdown, timed_out_comparison())

      assert markdown =~
               "Timeout kills are scored as survived (configuration: timeouts: :survived)\n\n"

      assert markdown =~ "| killed (assertion) | killed (timeout), scored as survived |\n"
      refute text(:human, comparison()) =~ "Timeout kills are scored"
    end

    test "json gives the scoring and each entry's scored status" do
      doc =
        :json |> View.render(timed_out_comparison()) |> IO.iodata_to_binary() |> Jason.decode!()

      assert doc["timeouts"] == "survived"

      assert [%{"b" => %{"status" => "killed", "kill_kind" => "timeout", "scored" => "survived"}}] =
               doc["changes"]
    end
  end

  test "json carries both sides, every change and the duration basis" do
    doc = :json |> View.render(comparison()) |> IO.iodata_to_binary() |> Jason.decode!()
    assert doc["timeouts"] == "killed"
    assert doc["kind"] == "compare"
    assert doc["pairing"] == "key"
    assert doc["blocking"] == 1
    assert doc["a"]["score"] == %{"stryker" => 50.0, "mutare" => 66.7}
    assert doc["b"]["counts"]["survived"] == 2

    assert [
             %{
               "blocking" => true,
               "core" => true,
               "a" => %{"status" => "killed", "kill_kind" => "assertion"},
               "b" => %{"status" => "survived"}
             },
             _
           ] = doc["changes"]

    assert [%{"id" => "Client.retry/2:integer:77ab012"}] = doc["only_a"]
    assert %{"name" => "sync", "a" => nil, "b" => 7, "delta" => nil} in doc["phases"]
    assert doc["durations"]["basis"] =~ "recorded per-mutant durations"
    assert hd(doc["durations"]["largest"])["delta"] == -6
  end

  test "markdown has the blocking table, scores and times" do
    output = text(:markdown, comparison())
    assert output =~ "## Juggernaut comparison\n\n"

    assert output =~
             "### Blocking: killed in A, not killed in B, on core (1)\n\n| Mutant | Where | A | B |\n| --- | --- | --- | --- |\n"

    assert output =~
             "| `Grant.check/2:relational:4be1c09` | `lib/demo/grant.ex:41` | killed (assertion) | survived |\n"

    assert output =~
             "| stryker | 50.0% | 40.0% | -10.0 | Stryker: killed / (killed + survived + no coverage); Juggernaut's formula |\n"

    assert output =~ "| wall | 41.2 s | 20.0 s | -21.2 s |\n"
    assert output =~ "per-mutant time recorded for the 2 pairs"

    run = Fixtures.run()
    same = text(:markdown, Compare.compare(Compare.side(run), Compare.side(run)))
    assert same =~ "### Other status changes (0)\n\nNone.\n"
    assert same =~ "\n### Only in A (0)\n\nNone.\n"
    assert same =~ "\n### Only in B (0)\n\nNone.\n"
    refute same =~ "Largest changes"
  end

  test "markdown lists the counts, the largest duration changes and every unpaired mutant" do
    output = text(:markdown, comparison())

    assert output =~
             "### Counts\n\n|  | A | B | Δ |\n| --- | --- | --- | --- |\n| mutants | 6 | 6 | 0 |\n"

    assert output =~ "| pending | 1 | 0 | -1 |\n"

    assert output =~
             "\nLargest changes (2 of 2 that changed):\n\n" <>
               "- `Client.backoff/1:integer:0a91c3e` 18 ms → 12 ms (-6 ms)\n" <>
               "- `Grant.check/2:relational:4be1c09` 31 ms → 25 ms (-6 ms)\n"

    header = "| Mutant | Where | Operator | Status |\n| --- | --- | --- | --- |\n"

    assert output =~
             "\n### Only in A (1)\n\n" <>
               header <>
               "| `Client.retry/2:integer:77ab012` | `lib/demo/client.ex:122:5` | integer | pending |\n"

    assert output =~
             "\n### Only in B (1)\n\n" <>
               header <>
               "| `Client.backoff/1:integer:9999999` | `lib/demo/client.ex:106:5` | integer | survived |\n"
  end

  test "markdown lists every unpaired report mutant, escaping a pipe in its operator" do
    {:ok, report} = MTE.read("test/fixtures/mte/notbot-mutare.json")
    [first | rest] = report.entries
    report = %{report | entries: [%{first | operator: "a|b"} | rest]}
    output = text(:markdown, Compare.compare(report, Compare.side(Fixtures.run())))

    [_, only_a] = Regex.run(~r/### Only in A \(205\)\n\n(.*?)\n### Only in B/s, output)
    assert length(Regex.scan(~r/^\| `#\S+` \|/m, only_a)) == 205
    assert only_a =~ "| a\\|b | "
  end
end
