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

    assert Enum.map(decoded.values, &elem(&1, 0)) == ~w(format kind summary survivors page)
    assert decoded["summary"]["thresholds"]["per"] == "file"

    assert [survivor] = decoded["survivors"]
    assert survivor["verify"] == "mix juggernaut.check 0a91c3e --format agent"

    assert survivor["status"] == "survived" and survivor["tests_ran"] != []
    assert decoded["page"]["more"] == 1
    assert decoded["page"]["next"] =~ "--run 20261123T150102Z-7f3a --page 2"

    last = Fixtures.run() |> Brief.agent(@opts) |> Jason.encode!() |> Jason.decode!()
    assert last["page"]["next"] == nil
  end
end
