defmodule Juggernaut.View.BriefTest do
  use ExUnit.Case, async: true

  alias Juggernaut.Fixtures
  alias Juggernaut.Result
  alias Juggernaut.View.Brief

  @opts [timeouts: :killed, thresholds: [core: 100, changed: 80, per: :file]]

  test "progress shows phases and survivors, and nothing else" do
    run = Fixtures.run()
    [mutant | _] = run.mutants
    survived = %Result{mutant_id: mutant.id, status: :survived, reason: "a cast to X"}

    assert Brief.progress({:phase, :compile, 12}) == "phase compile: 12 ms"

    assert Brief.progress({:result, survived, mutant}) ==
             "survived #{mutant.id} #{mutant.file}:#{elem(mutant.location.start, 0)} (a cast to X)"

    assert Brief.progress({:result, %{survived | status: :killed}, mutant}) == nil
    assert Brief.progress({:other, 1}) == nil
  end

  test "survivors are the survived and uncovered mutants, core first" do
    run = Fixtures.run()
    statuses = run |> Brief.survivors() |> Enum.map(fn {_m, r} -> r.status end)
    assert statuses == [:survived, :no_coverage]

    with_timeouts = run |> Brief.survivors(timeouts: :survived) |> length()
    assert with_timeouts == 3
  end

  test "the human summary names counts, scores, survivors, phases and the verdict" do
    text = Brief.human(Fixtures.run(), @opts)

    assert text =~
             "Run 20261123T150102Z-7f3a: gate lane, changed scope, 2 files, seed 1234, commit 84d4297 (dirty)"

    assert text =~ "Mutants 6: killed 2, survived 1, no_coverage 1, ignored 1"
    assert text =~ "Kill kinds: assertion 1, exception 0, timeout 1, crash 0, boot 0"
    assert text =~ "Survivors (2, page 1):"
    assert text =~ "Client.backoff/1:integer:0a91c3e  lib/demo/client.ex:106"
    assert text =~ "Phases (ms): "
    assert text =~ "Verdict: incomplete (exit 1)"
    assert text =~ "  changed: lib/demo/client.ex scored 0.0 < 80"
    assert text =~ "  incomplete: mutants were left pending"
  end

  test "the human summary pages survivors and says how many more" do
    text = Brief.human(Fixtures.run(), @opts ++ [per_page: 1])
    assert text =~ "  1 more, see --page 2"
    refute Brief.human(Fixtures.run(), @opts ++ [per_page: 1, page: 2]) =~ "more, see"
  end

  test "the agent document keeps its keys in order and pages survivors" do
    document = Fixtures.run() |> Brief.agent(@opts ++ [per_page: 1]) |> Jason.encode!()
    decoded = Jason.decode!(document, objects: :ordered_objects)

    assert Enum.map(decoded.values, &elem(&1, 0)) ==
             ~w(format kind summary survivors not_scored page)

    assert decoded["summary"]["thresholds"]["per"] == "file"

    assert [survivor] = decoded["survivors"]
    assert survivor["verify"] == "mix juggernaut.check 0a91c3e --format agent"

    assert survivor["status"] == "survived" and survivor["tests_ran"] != []
    assert decoded["page"]["more"] == 1

    assert decoded["page"]["next"] ==
             "mix juggernaut.survivors --run 20261123T150102Z-7f3a --page 2 --per-page 1 --format agent"

    last = Fixtures.run() |> Brief.agent(@opts) |> Jason.encode!() |> Jason.decode!()
    assert last["page"]["next"] == nil
  end

  test "the agent summary counts the files mutated, whatever the scope" do
    run = Fixtures.run()

    # Only a --files scope lists files; the count is of the files with mutants.
    for scope <- [%{kind: :full, ref: nil, files: []}, %{kind: :since, ref: "main", files: []}] do
      decoded = %{run | scope: scope} |> Brief.agent(@opts) |> Jason.encode!() |> Jason.decode!()
      assert decoded["summary"]["scope"]["files"] == 2
    end
  end

  test "the agent document lists every mutant that was not scored, with its reason" do
    run = Fixtures.run()
    [first | _] = run.mutants
    harness = %Result{mutant_id: first.id, status: :harness_error, reason: "worker died twice"}
    run = %{run | results: Map.put(run.results, first.id, harness)}

    decoded = run |> Brief.agent(@opts) |> Jason.encode!() |> Jason.decode!()

    assert [
             %{"id" => id, "status" => "harness_error", "reason" => "worker died twice"},
             %{"id" => "Client.retry/2:integer:77ab012", "status" => "pending"}
           ] = Enum.sort_by(decoded["not_scored"], &(&1["status"] != "harness_error"))

    assert id == first.id
    assert Enum.all?(decoded["not_scored"], &(&1["file"] && &1["line"] && &1["function"]))
  end

  defp reuse_run do
    run = Fixtures.run()

    summary = %{
      run.summary
      | reused: %{results: 2, recorded_ms: 51_200},
        triage_claims: [
          %{
            "id" => "Grant.check/2:relational:4be1c09",
            "core" => true,
            "acked" => false,
            "state" => "unacked",
            "reason" => "same",
            "by" => "agent:b"
          },
          %{
            "id" => "Client.backoff/1:integer:0a91c3e",
            "core" => false,
            "acked" => false,
            "state" => "applies",
            "reason" => "cap",
            "by" => nil
          },
          %{
            "id" => "Client.retry/2:integer:77ab012",
            "core" => false,
            "acked" => false,
            "state" => "lapsed",
            "reason" => "x",
            "by" => nil
          }
        ],
        weakening: [
          %{
            "kind" => "skip_tag",
            "file" => "test/a_test.exs",
            "detail" => nil,
            "commit" => "c0ffee"
          },
          %{
            "kind" => "assertions_deleted",
            "file" => "test/b_test.exs",
            "detail" => "2 assertions removed",
            "commit" => "c0ffee"
          }
        ]
    }

    %{run | summary: summary}
  end

  test "the human summary reports reused results by recorded time, claims and weakening" do
    text = Brief.human(reuse_run(), @opts)

    assert text =~ "Reused 2 results (recorded run time 51.2 s)"

    assert text =~
             "Triage: Grant.check/2:relational:4be1c09 claimed equivalent, not applied: core, needs a human's --ack"

    assert text =~ "Triage: Client.backoff/1:integer:0a91c3e equivalent (cap)"

    assert text =~
             "Triage: Client.retry/2:integer:77ab012 claim lapsed (its function changed); the mutant ran"

    assert text =~
             "Weakened tests since c0ffee: skip_tag in test/a_test.exs; cached results of that commit were not reused"

    assert text =~ "assertions_deleted in test/b_test.exs (2 assertions removed)"

    run = Fixtures.run()
    none = %{run | summary: %{run.summary | reused: %{results: 0, recorded_ms: 0}}}
    refute Brief.human(none, @opts) =~ "Reused"
  end

  test "the agent summary carries reuse, claims and weakening, keys in order" do
    decoded =
      reuse_run()
      |> Brief.agent(@opts)
      |> Jason.encode!()
      |> Jason.decode!(objects: :ordered_objects)

    summary = decoded["summary"]
    keys = Enum.map(summary.values, &elem(&1, 0))

    assert Enum.take(keys, -6) ==
             ~w(new_ignores triage_claims weakening durations_ms reused recycles)

    assert Enum.map(summary["reused"].values, &elem(&1, 0)) == ~w(results recorded_ms basis)
    assert summary["reused"]["recorded_ms"] == 51_200

    assert Enum.map(hd(summary["triage_claims"]).values, &elem(&1, 0)) ==
             ~w(id core acked state reason by)

    assert Enum.map(hd(summary["weakening"]).values, &elem(&1, 0)) == ~w(kind file detail commit)
  end
end
