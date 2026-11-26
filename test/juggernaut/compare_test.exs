defmodule Juggernaut.CompareTest do
  use Juggernaut.UnitCase, async: true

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

    test "kills only an integration test made, and kills whose test lane changed", %{c: c} do
      # A: the relational kill is integration-only; B: it survives, and the boolean timeout
      # kill, a unit kill in A, comes only from an integration test.
      assert {c.a.integration_only, c.b.integration_only} == {1, 1}
      assert [%{to: :integration, core: true} = change] = c.lane_changes
      assert change.a.id == "Grant.check/2:boolean:91aa0e2"
      assert {change.a.test_lane, change.b.test_lane} == {:unit, :integration}
    end

    test "a kill scored as survived has no test lane change" do
      c =
        Compare.compare(Compare.side(Fixtures.run()), Compare.side(run_b()), timeouts: :survived)

      assert c.lane_changes == []
      assert {c.a.integration_only, c.b.integration_only} == {1, 0}
    end
  end

  describe "timeouts as the configuration scores them" do
    # B is A with the core relational kill turned into a timeout kill.
    defp timed_out do
      run = Fixtures.run()
      id = "Grant.check/2:relational:4be1c09"
      %{run | results: Map.update!(run.results, id, &%{&1 | kill_kind: :timeout})}
    end

    test "scored as killed (the default), a timeout kill is no change" do
      c = Compare.compare(Compare.side(Fixtures.run()), Compare.side(timed_out()))
      assert c.timeouts == :killed
      assert {c.blocking, c.changes} == {0, []}
      assert {c.a.stryker, c.b.stryker} == {50.0, 50.0}
    end

    test "scored as survived, a core kill lost to a timeout is blocking and scores lower" do
      a = Compare.side(Fixtures.run())
      c = Compare.compare(a, Compare.side(timed_out()), timeouts: :survived)
      assert c.timeouts == :survived
      assert c.blocking == 1

      assert [%{blocking: true, core: true, a: a_entry, b: b_entry}] = c.changes
      assert {a_entry.status, a_entry.scored} == {:killed, :killed}
      assert {b_entry.status, b_entry.kill_kind, b_entry.scored} == {:killed, :timeout, :survived}

      # A's boolean timeout kill is scored as survived on both sides.
      assert {c.a.stryker, c.a.mutare} == {25.0, 33.3}
      assert {c.b.stryker, c.b.mutare} == {0.0, 0.0}
      assert c.a.counts.killed == 2 and c.a.timeouts == 1
    end

    test "a report's Timeout kill is scored the same way" do
      run = Fixtures.run()
      report = Compare.side(run)
      relational = "Grant.check/2:relational:4be1c09"

      report = %{
        report
        | kind: :report,
          entries:
            Enum.map(report.entries, fn
              %{id: ^relational} = e -> %{e | kill_kind: :timeout}
              e -> e
            end)
      }

      assert %{blocking: 0, changes: []} = Compare.compare(report, Compare.side(run))

      c = Compare.compare(report, Compare.side(run), timeouts: :survived)
      assert c.blocking == 0
      assert [%{a: %{scored: :survived}, b: %{scored: :killed}}] = c.changes
    end
  end

  describe "a mutant B never ran" do
    # B is A with every result pending: a run that tested nothing.
    defp untested do
      run = Fixtures.run()

      %{
        run
        | results:
            Map.new(run.results, fn {id, r} -> {id, %{r | status: :pending, kill_kind: nil}} end)
      }
    end

    test "killed in A and pending in B on core is blocking, so an empty run never looks clean" do
      c = Compare.compare(Compare.side(Fixtures.run()), Compare.side(untested()))

      blocking = Enum.filter(c.changes, & &1.blocking)
      assert c.blocking == length(blocking) and c.blocking >= 1

      for change <- blocking do
        assert change.core and change.a.scored == :killed and change.b.status == :pending
      end

      # A kill off core that B left pending is a change, not blocking.
      refute Enum.any?(c.changes, &(&1.blocking and not &1.core))
    end
  end

  describe "pairing a report where the tools place a mutant differently" do
    defp e(id, line, column, operator, replacement, status \\ :killed) do
      %{
        id: id,
        key: nil,
        file: "lib/a.ex",
        line: line,
        column: column,
        end: {line, column + 5},
        operator: operator,
        variant: nil,
        replacement: replacement,
        status: status,
        kill_kind: if(status == :killed, do: :assertion),
        test_lane: nil,
        duration_ms: 1,
        reused?: false,
        core?: true,
        doubt?: false
      }
    end

    defp side(kind, entries),
      do: %{kind: kind, label: "x", entries: entries, phases: [], wall_ms: nil}

    test "a column one apart, a moved pipe, a clause-start pattern and the tool's own name pair" do
      # As Mutare 0.5.1 and Juggernaut place them on notbot (B7): convention columns one
      # apart, a pipe's call_removal on the pipe's first line or on the call's, and
      # pattern_wildcard at the clause start or at each variable.
      report =
        side(:report, [
          e("#1", 39, 8, "convention", ":ok"),
          e("#2", 39, 28, "convention", ":ok"),
          e("#3", 26, 5, "call_removal", "input |> Enum.map(f)"),
          e("#4", 47, 8, "pattern_wildcard", "f(%{a: _, b: b})"),
          e("#5", 47, 8, "pattern_wildcard", "f(%{a: a, b: _})"),
          e("#6", 84, 20, "string", ~s("mutare")),
          e("#7", 90, 3, "convention", ":ok")
        ])

      run =
        side(:run, [
          e("C.f/1:convention:1", 39, 7, "convention", "{:ok, reason}"),
          e("C.f/1:convention:2", 39, 27, "convention", "{:ok, reason}", :survived),
          e("C.f/1:call_removal:3", 28, 5, "call_removal", ""),
          e("C.f/1:pattern_wildcard:4", 47, 51, "pattern_wildcard", "_"),
          e("C.f/1:pattern_wildcard:5", 47, 73, "pattern_wildcard", "_"),
          e("C.f/1:string:6", 84, 20, "string", ~s("juggernaut")),
          e("C.f/1:conditional:7", 90, 3, "conditional", "true")
        ])

      c = Compare.compare(report, run)

      pairs = for %{a: a, b: b} <- c.changes, do: {a.id, b.id}
      assert c.paired == 6
      assert c.near == 5
      # The status difference on a near pair is seen, and blocking (core).
      assert pairs == [{"#2", "C.f/1:convention:2"}]
      assert c.blocking == 1
      # A different family at the same place is never paired.
      assert Enum.map(c.only_a, & &1.id) == ["#7"]
      assert Enum.map(c.only_b, & &1.id) == ["C.f/1:conditional:7"]
    end

    test "mutants at one place that cannot be told apart stay unpaired" do
      report = side(:report, [e("#1", 5, 3, "string", "a"), e("#2", 5, 3, "string", "b")])
      run = side(:run, [e("M:1", 5, 4, "string", "c"), e("M:2", 5, 4, "string", "d")])
      c = Compare.compare(report, run)
      assert c.paired == 0 and c.near == 0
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
