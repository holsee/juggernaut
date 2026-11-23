defmodule Juggernaut.CompareTest do
  use ExUnit.Case, async: true

  alias Juggernaut.Compare
  alias Juggernaut.Fixtures
  alias Juggernaut.Import.MTE
  alias Juggernaut.Mutant
  alias Juggernaut.Result

  @report "test/fixtures/mte/notbot-mutare.json"

  @replacements %{
    "#100" => ":mutare",
    "#101" => "~s()",
    "#102" => "~s(mutare)",
    "#108" => "review[\"updated_at\"]&&review[\"created_at\"]"
  }

  defp run_b, do: Fixtures.later_run()

  describe "two runs" do
    setup do
      %{c: Compare.compare(Compare.side(Fixtures.run()), Compare.side(run_b()))}
    end

    test "pair by key and list each side's unpaired mutants", %{c: c} do
      assert c.pairing == :key
      assert c.paired == 5
      assert Enum.map(c.only_a, & &1.id) == ["Client.retry/2:integer:77ab012"]
      assert Enum.map(c.only_b, & &1.id) == ["Client.backoff/1:integer:9999999"]
    end

    test "status changes, blocking class first", %{c: c} do
      assert c.blocking == 1
      assert [blocking, other] = c.changes
      assert blocking.blocking and blocking.core
      assert {blocking.a.status, blocking.b.status} == {:killed, :survived}
      assert blocking.a.id == "Grant.check/2:relational:4be1c09"
      refute other.blocking
      assert {other.a.status, other.b.status} == {:survived, :killed}
    end

    test "counts and both score formulas per side", %{c: c} do
      assert c.a.counts.killed == 2 and c.a.counts.pending == 1
      assert c.b.counts.survived == 2 and c.b.counts.pending == 0
      assert {c.a.stryker, c.a.mutare} == {50.0, 66.7}
      assert {c.b.stryker, c.b.mutare} == {40.0, 50.0}
      assert c.a.timeouts == 1
    end

    test "phase and wall clocks, and recorded per-mutant durations of pairs both ran", %{c: c} do
      assert %{name: "compile", a: 3120, b: 1560, delta: -1560} in c.phases
      assert %{name: "sync", a: nil, b: 7, delta: nil} in c.phases
      assert {c.a.wall_ms, c.b.wall_ms} == {41_230, 20_000}
      # The reused boolean kill is left out; relational and backoff ran on both sides.
      assert c.durations.pairs == 2
      assert {c.durations.a_ms, c.durations.b_ms} == {49, 37}
      assert Enum.map(c.durations.largest, & &1.delta) == [-6, -6]
    end
  end

  describe "a Mutare report against a run" do
    setup do
      {:ok, report} = MTE.read(@report)
      %{report: report, c: Compare.compare(report, Compare.side(reviews_run(report)))}
    end

    # A run whose mutants are the report's reviews.ex mutants, with a few differences: #100
    # and #108 render their replacement differently (they still pair), #101 and #102 share a
    # location and differ (they cannot pair), and #109 survives (the blocking class).
    defp reviews_run(report) do
      entries = Enum.filter(report.entries, &(&1.file == "lib/notbot/brain/reviews.ex"))

      pairs =
        for entry <- entries do
          replacement = Map.get(@replacements, entry.id, entry.replacement)
          status = if entry.id == "#109", do: :survived, else: :killed

          id = "Reviews.f/1:#{entry.operator}:#{String.trim_leading(entry.id, "#")}0000"

          mutant = %Mutant{
            id: id,
            key: id,
            file: entry.file,
            module: Notbot.Brain.Reviews,
            function: {:f, 1},
            operator: String.to_atom(entry.operator),
            location: %{start: {entry.line, entry.column}, end: entry.end},
            replacement: replacement,
            core?: true
          }

          {mutant,
           %Result{
             mutant_id: id,
             status: status,
             kill_kind: if(status == :killed, do: :assertion)
           }}
        end

      Fixtures.run(
        mutants: Enum.map(pairs, &elem(&1, 0)),
        results: Map.new(pairs, fn {m, r} -> {m.id, r} end)
      )
    end

    test "pairs by location, family and replacement, then by unique location", %{c: c} do
      assert c.pairing == :location
      assert c.paired == 9
      assert length(c.only_a) == 196
      assert c.only_b |> Enum.map(& &1.replacement) |> Enum.sort() == ["~s()", "~s(mutare)"]
      refute Enum.any?(c.only_a, &(&1.id in ["#100", "#108"]))
    end

    test "flags Mutare killed, Juggernaut survived on core as blocking", %{c: c} do
      assert c.blocking == 1

      assert [%{blocking: true, a: %{id: "#109", status: :killed}, b: %{status: :survived}}] =
               c.changes
    end

    test "scores the report under both formulas", %{c: c, report: report} do
      assert length(report.entries) == 205

      assert c.a.counts |> Map.take([:killed, :survived, :no_coverage, :ignored]) == %{
               killed: 200,
               survived: 1,
               no_coverage: 1,
               ignored: 3
             }

      assert {c.a.stryker, c.a.mutare} == {99.0, 99.5}
      assert c.a.wall_ms == nil
      assert c.phases |> Enum.all?(&is_nil(&1.a))
    end
  end
end
