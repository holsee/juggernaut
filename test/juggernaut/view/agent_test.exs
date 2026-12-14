defmodule Juggernaut.View.AgentTest do
  use Juggernaut.UnitCase, async: true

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

    assert keys(doc) == [
             "format",
             "kind",
             "summary",
             "survivors",
             "not_scored",
             "invalid_mutants",
             "integration_only",
             "page"
           ]

    assert keys(doc["summary"]) == [
             "run_id",
             "verdict",
             "exit_code",
             "advisory",
             "error",
             "lane",
             "scope",
             "commit",
             "dirty",
             "seed",
             "counts",
             "kill_kinds",
             "signal_deaths",
             "score",
             "thresholds",
             "failures",
             "new_ignores",
             "new_ignores_since",
             "triage_claims",
             "weakening",
             "durations_ms",
             "reused",
             "cache_written",
             "recycles"
           ]

    assert keys(doc["summary"]["reused"]) == ~w(results recorded_ms basis miss verify)

    assert doc["summary"]["reused"]["miss"]["globals"] == nil
    assert keys(doc["summary"]["reused"]["miss"]["mutants"]) == ~w(new code)
    assert doc["summary"]["reused"]["miss"]["unkeyed"] == []

    assert keys(doc["summary"]["cache_written"]) == ~w(written entries reason)

    assert keys(doc["summary"]["counts"]) ==
             ~w(mutants killed survived no_coverage timeout ignored equivalent compile_error unproven harness_error pending reused integration_only)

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
             "selection_reason",
             "tests_ran",
             "nearest_miss",
             "suggested_test_file",
             "verify"
           ]
  end

  test "the summary counts deaths by signal with a mutant on, by signal, most first" do
    deaths = %{"SIGABRT" => 1, "SIGKILL" => 2, "SIGTERM" => 2}
    summary = %{run().summary | signal_deaths: deaths}
    doc = decode(Agent.render(run(summary: summary), @opts))

    assert keys(doc["summary"]["signal_deaths"]) == ["SIGKILL", "SIGTERM", "SIGABRT"]
    assert doc["summary"]["signal_deaths"]["SIGKILL"] == 2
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

  test "the scope names the core patterns that matched nothing, [] when none did" do
    scope = %{kind: :files, ref: nil, files: [], unmatched_core: ["lib/biling/**", "Demo.Nope"]}
    doc = Jason.decode!(IO.iodata_to_binary(Agent.render(run(scope: scope), [])))
    assert doc["summary"]["scope"]["unmatched_core"] == ["lib/biling/**", "Demo.Nope"]
    # A scope with no :core key is not a core run.
    assert doc["summary"]["scope"]["core"] == false

    core =
      Jason.decode!(
        IO.iodata_to_binary(
          Agent.render(run(scope: %{scope | files: []} |> Map.put(:core, true)), [])
        )
      )

    assert core["summary"]["scope"]["core"] == true

    doc = Jason.decode!(IO.iodata_to_binary(Agent.render(run(), [])))
    assert doc["summary"]["scope"]["unmatched_core"] == []
  end

  test "the scope names the core files that scored no mutant, [] when every one did" do
    scope = %{kind: :files, ref: nil, files: [], unscored_core: ["lib/s.ex", "lib/t.ex"]}
    doc = Jason.decode!(IO.iodata_to_binary(Agent.render(run(scope: scope), [])))
    assert doc["summary"]["scope"]["unscored_core"] == ["lib/s.ex", "lib/t.ex"]

    doc = Jason.decode!(IO.iodata_to_binary(Agent.render(run(), [])))
    assert doc["summary"]["scope"]["unscored_core"] == []
  end

  # HOL-212: an agent reads the summary, so it says what widened the changed scope, and
  # that a scope could not be widened (a pass on nothing tested).
  test "the scope says what widened it, null when nothing did" do
    for core <- [true, false] do
      scope = %{kind: :changed, ref: "main", files: [], widened: %{by: ["mix.exs"], core: core}}
      doc = Jason.decode!(IO.iodata_to_binary(Agent.render(run(scope: scope), [])))
      assert doc["summary"]["scope"]["widened"] == %{"by" => ["mix.exs"], "core" => core}
    end

    doc = Jason.decode!(IO.iodata_to_binary(Agent.render(run(), [])))
    assert Map.fetch!(doc["summary"]["scope"], "widened") == nil
  end

  test "the scope lists the changed tests followed by name, [] when there are none" do
    followed = [
      %{test: "test/a_test.exs", sources: ["lib/a.ex"]},
      %{test: "test/x_test.exs", sources: []}
    ]

    scope = %{kind: :changed, ref: "main", files: [], followed_by_name: followed}
    doc = Jason.decode!(IO.iodata_to_binary(Agent.render(run(scope: scope), [])))

    assert doc["summary"]["scope"]["followed_by_name"] == [
             %{"test" => "test/a_test.exs", "sources" => ["lib/a.ex"]},
             %{"test" => "test/x_test.exs", "sources" => []}
           ]

    doc = Jason.decode!(IO.iodata_to_binary(Agent.render(run(), [])))
    assert doc["summary"]["scope"]["followed_by_name"] == []
  end

  # HOL-320: a coverage index lost to a store moved aside is never silent.
  test "the scope names a coverage index moved aside, and has no key without one" do
    old = "/p/_build/juggernaut-old-20261207T080000Z/coverage/index.etf"
    scope = %{kind: :changed, ref: "main", files: [], index_moved_aside: old}
    doc = Jason.decode!(IO.iodata_to_binary(Agent.render(run(scope: scope), [])))
    assert doc["summary"]["scope"]["index_moved_aside"] == old

    doc = Jason.decode!(IO.iodata_to_binary(Agent.render(run(), [])))
    refute Map.has_key?(doc["summary"]["scope"], "index_moved_aside")
  end

  test "the summary counts the files mutated, whatever the scope" do
    for scope <- [%{kind: :full, ref: nil, files: []}, %{kind: :since, ref: "main", files: []}] do
      doc = Jason.decode!(IO.iodata_to_binary(Agent.render(run(scope: scope), [])))
      assert doc["summary"]["scope"]["files"] == 2
    end
  end

  test "every mutant that was not scored is listed with its reason, never paged" do
    run = run()
    [first | _] = run.mutants
    harness = %Result{mutant_id: first.id, status: :harness_error, reason: "worker died twice"}
    run = %{run | results: Map.put(run.results, first.id, harness)}

    doc = Jason.decode!(IO.iodata_to_binary(Agent.render(run, per_page: 1)))

    assert [
             %{"id" => id, "status" => "harness_error", "reason" => "worker died twice"},
             %{"id" => "Client.retry/2:integer:77ab012", "status" => "pending"}
           ] = Enum.sort_by(doc["not_scored"], &(&1["status"] != "harness_error"))

    assert id == first.id
    assert Enum.all?(doc["not_scored"], &(&1["file"] && &1["line"] && &1["function"]))
  end

  test "a run that ends with harness errors says what kind they are and if a retry can help" do
    doc = Jason.decode!(IO.iodata_to_binary(Agent.render(Fixtures.harness_run(), [])))

    assert doc["summary"]["error"] == %{
             "category" => "control",
             "retry" => false,
             "message" => "1 mutant hit a harness error"
           }

    assert [%{"status" => "harness_error", "category" => "control", "retry" => false}] =
             doc["not_scored"]
  end

  test "an unproven mutant goes in not_scored with its reason, as a compile error does" do
    run = Fixtures.unproven_run()
    [first | _] = run.mutants
    compile_error = %Result{mutant_id: first.id, status: :compile_error, reason: "nope"}
    run = %{run | results: Map.put(run.results, first.id, compile_error)}
    doc = Jason.decode!(IO.iodata_to_binary(Agent.render(run, [])))

    assert %{"status" => "compile_error", "reason" => "nope", "origin" => nil} =
             Enum.find(doc["not_scored"], &(&1["id"] == first.id))

    # It is also an invalid mutant (HOL-382), listed with its cause.
    assert [%{"id" => id, "cause" => "rejected", "reason" => "nope"}] = doc["invalid_mutants"]
    assert id == first.id

    unproven = Enum.filter(doc["not_scored"], &(&1["status"] == "unproven"))

    assert length(unproven) == 3 and doc["summary"]["counts"]["unproven"] == 3
    assert Enum.all?(unproven, &(&1["reason"] =~ "poison isolation stopped after 32 compiles"))
    # Why each is unproven: the build left it (D-3).
    assert Enum.all?(unproven, &(&1["origin"] == "build"))
  end

  test "a control failure goes with its mutant in not_scored" do
    run = Fixtures.harness_run()
    {id, result} = Enum.find(run.results, fn {_id, r} -> r.status == :harness_error end)

    why = %{
      "status" => "ok",
      "message" => "first failure",
      "tests" => ["t:1"],
      "failures" => [],
      "running" => []
    }

    run = %{run | results: Map.put(run.results, id, %{result | control_failure: why})}
    doc = Jason.decode!(IO.iodata_to_binary(Agent.render(run, [])))
    assert [%{"id" => ^id, "control_failure" => ^why}] = doc["not_scored"]
  end

  test "any other run has no error, and a mutant left unrun no category" do
    doc = Jason.decode!(IO.iodata_to_binary(Agent.render(run(), [])))
    assert Map.fetch!(doc["summary"], "error") == nil
    assert [%{"status" => "pending", "category" => nil, "retry" => nil}] = doc["not_scored"]
  end

  test "claims and weakening findings keep their keys in order" do
    run = run()

    claim = %{
      "id" => "a",
      "core" => true,
      "acked" => false,
      "state" => "unacked",
      "reason" => "same",
      "by" => nil
    }

    finding = %{
      "kind" => "skip_tag",
      "file" => "test/a_test.exs",
      "detail" => nil,
      "commit" => "c0ffee"
    }

    run = %{run | summary: %{run.summary | triage_claims: [claim], weakening: [finding]}}
    summary = decode(Agent.render(run, []))["summary"]

    assert keys(hd(summary["triage_claims"])) == ~w(id core acked state reason by)
    assert keys(hd(summary["weakening"])) == ~w(kind file detail commit)
    assert summary["recycles"] == 2 and summary["seed"] == run.seed
  end

  test "the mutant object of a check carries the kill and the job time" do
    run = run()
    mutant = Enum.find(run.mutants, &(&1.id == "Grant.check/2:relational:4be1c09"))
    doc = mutant |> Agent.mutant(run.results[mutant.id]) |> Jason.encode!() |> Jason.decode!()

    assert doc["status"] == "killed" and doc["kill_kind"] == "assertion"
    assert doc["test_lane"] == "integration"
    assert doc["killed_by"] == "test/demo/grant_test.exs:12"
    assert doc["verify"] == "mix juggernaut.check 4be1c09 --format agent"
  end

  test "every kill only an integration test made is listed, never paged" do
    doc = Jason.decode!(IO.iodata_to_binary(Agent.render(run(), per_page: 1)))

    assert doc["integration_only"] == [
             %{
               "id" => "Grant.check/2:relational:4be1c09",
               "core" => true,
               "file" => "lib/demo/grant.ex",
               "line" => 41,
               "function" => "Demo.Grant.check/2",
               "operator" => "relational",
               "variant" => ">=",
               "killed_by" => "test/demo/grant_test.exs:12"
             }
           ]

    assert doc["summary"]["counts"]["integration_only"] == 1

    ordered = decode(Agent.render(run(), []))

    assert keys(hd(ordered["integration_only"])) ==
             ~w(id core file line function operator variant killed_by)
  end
end
