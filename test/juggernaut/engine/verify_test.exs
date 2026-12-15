defmodule Juggernaut.Engine.VerifyTest do
  @moduledoc """
  The verification of cached kills (`DESIGN.md` §10.10, HOL-610): which reused results
  are verified, on which tests, and what each outcome makes of them.
  """
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Engine.Verify
  alias Juggernaut.Mutant
  alias Juggernaut.Result
  alias Juggernaut.Runner.Schedule
  alias Juggernaut.TestRef

  @a {T, :"test a"}
  @b {T, :"test b"}
  @gone {T, :"test gone"}
  @k {I, :"test k"}

  defp ref({module, name}),
    do: %TestRef{
      id: "test/t_test.exs:1",
      module: module,
      name: name,
      file: "test/t_test.exs",
      line: 1
    }

  defp kill(id, killer, kind \\ :assertion),
    do: %Result{
      mutant_id: id,
      status: :killed,
      kill_kind: kind,
      killed_by: killer && ref(killer),
      tests: [ref(@a), ref(@b)],
      reused_from: "run-1"
    }

  defp result(id, status), do: %Result{mutant_id: id, status: status, reused_from: "run-1"}

  defp mutant(id), do: %Mutant{id: id, key: "key-" <> id, switch: 1, file: "lib/x.ex"}

  describe "wanted?/2" do
    test "in any lane but the inner, and only when the run reads the cache" do
      assert Verify.wanted?(%{lane: :gate, verify?: true}, :read_write)
      assert Verify.wanted?(%{lane: :gate, verify?: true}, :read)
      assert Verify.wanted?(%{lane: :release, verify?: true}, :read)
      refute Verify.wanted?(%{lane: :inner, verify?: true}, :read)
      refute Verify.wanted?(%{lane: :gate, verify?: true}, :off)
      refute Verify.wanted?(%{lane: :gate, verify?: false}, :read_write)
    end
  end

  describe "split/2" do
    test "holds only the kills, each on its killing test" do
      reused = [
        kill("k", @b),
        result("s", :survived),
        result("n", :no_coverage),
        result("e", :equivalent),
        result("i", :ignored),
        result("c", :compile_error)
      ]

      split = Verify.split(reused, [@a, @b])
      assert [{%Result{mutant_id: "k"}, [@b]}] = split.held
      assert Enum.map(split.kept, & &1.mutant_id) == ~w(s n e i c)
      assert split.fresh == []
    end

    test "a kill with no killed_by is verified on the tests it recorded" do
      assert %{held: [{_, [@a, @b]}]} = Verify.split([kill("k", nil)], [@a, @b])
    end

    test "a timeout kill is measured fresh, never verified" do
      timeout = kill("t", @a, :timeout)
      assert %{held: [], kept: [], fresh: [{^timeout, :timeout}]} = Verify.split([timeout], [@a])
    end

    test "a kill whose killing test is gone is measured fresh" do
      gone = kill("g", @gone)
      assert %{held: [], fresh: [{^gone, :missing}]} = Verify.split([gone], [@a, @b])
    end
  end

  # The schedule options of a run whose mutants "u" (unit tests), "m" (both lanes), "i"
  # (integration only), "s" (the suite), "w" (warm-first) and "b" (boot lane) are covered
  # as their names say, with @b slow enough to set the unit lane's limits and @k the
  # integration lane's.
  defp plan_opts do
    tests = %{selection: :tests}

    [
      selections: %{
        "u" => Map.put(tests, :tests, [@a, @b]),
        "m" => Map.put(tests, :tests, [@a, @b, @k]),
        "i" => Map.put(tests, :tests, [@k]),
        "s" => %{selection: :suite, tests: :all},
        "w" => %{selection: :boot, warm: Map.put(tests, :tests, [@a])},
        "b" => %{selection: :boot},
        "n" => %{selection: :none, reason: "no test reaches it"}
      },
      tests: [@a, @b, @k],
      durations: %{@a => 100_000, @b => 900_000, @k => 4_000_000},
      killers: %{},
      timeout: [multiplier: 2, min_ms: 1_000],
      integration: MapSet.new([@k]),
      integration_timeout: [multiplier: 3, min_ms: 5_000]
    ]
  end

  defp normal(ids) do
    plan = Schedule.plan(Enum.map(ids, &mutant/1), plan_opts())
    Map.new(plan.jobs, &{&1.mutant.id, &1})
  end

  describe "jobs/3" do
    test "runs each held mutant on its killing tests, selection :verify" do
      held = [{kill("u", @a), [@a]}]
      assert [job] = Verify.jobs(held, normal(~w(u)), plan_opts())
      assert job.mutant.id == "u"
      assert job.selection == :verify
      assert job.tests == [@a]
    end

    # Review round 2 (E1/E2): a verification is exactly the killing-test step of the
    # mutant's normal fresh job, so a test it cuts off is one a fresh run cuts off too.
    test "each verification job has the per-test timeout and deadline of the normal job" do
      normal = normal(~w(u m i s))

      held =
        for {id, killer} <- [{"u", @a}, {"m", @a}, {"s", @a}, {"m", @k}, {"i", @k}],
            do: {kill(id, killer), [killer]}

      for {job, {%{mutant_id: id}, [killer]}} <-
            Enum.zip(Verify.jobs(held, normal, plan_opts()), held) do
        expected = normal[id]
        # The killer alone would be timed far tighter than its normal job.
        alone = Schedule.job(expected.mutant, %{selection: :verify, tests: [killer]}, plan_opts())

        if killer == @a do
          assert {job.timeout_ms, job.deadline_ms} == {expected.timeout_ms, expected.deadline_ms}
          assert job.integration_timeouts == nil
        else
          assert {job.timeout_ms, job.deadline_ms} == expected.integration_timeouts
          assert job.integration_timeouts == expected.integration_timeouts
          assert job.integration == [@k]
        end

        assert job.timeout_ms >= alone.timeout_ms and job.deadline_ms >= alone.deadline_ms
      end

      # The killer alone (100 ms) would get the 1 s floor; the normal job's slowest test
      # (900 ms) gives 1.8 s.
      assert [%{timeout_ms: 1_800, deadline_ms: 2_000}] =
               Verify.jobs([{kill("u", @a), [@a]}], normal, plan_opts())
    end

    test "a job of both lanes keeps each lane's limits" do
      normal = normal(~w(m))
      assert [job] = Verify.jobs([{kill("m", nil), [@a, @k]}], normal, plan_opts())

      assert {job.timeout_ms, job.deadline_ms} ==
               {normal["m"].timeout_ms, normal["m"].deadline_ms}

      assert job.integration_timeouts == normal["m"].integration_timeouts
    end
  end

  describe "matched/2" do
    test "keeps the killing tests the normal job runs; a boot-lane or unselected kill is fresh" do
      ids = ~w(u i w b n)
      plan = Schedule.plan(Enum.map(ids, &mutant/1), plan_opts())

      held = [
        {kill("u", @a), [@a, @k]},
        {kill("i", @a), [@a]},
        {kill("w", @a), [@a]},
        {kill("b", @a), [@a]},
        {kill("n", @a), [@a]}
      ]

      split =
        Verify.matched(
          %{kept: [], held: held, fresh: [{kill("t", @a, :timeout), :timeout}]},
          plan
        )

      assert [{%{mutant_id: "u"}, [@a]}] = split.held

      assert Enum.map(split.fresh, fn {result, why} -> {result.mutant_id, why} end) ==
               [{"t", :timeout}, {"i", :missing}, {"w", :boot}, {"b", :boot}, {"n", :missing}]
    end
  end

  describe "outcome/2" do
    setup do
      ids = ~w(again survived unproven error timeout pending unrun)
      %{held: for(id <- ids, do: {kill(id, @a), [@a]})}
    end

    test "a kill again stands, verified; a harness error replaces it; anything else is measured",
         %{held: held} do
      error = %Result{mutant_id: "error", status: :harness_error, reason: "worker died"}

      again = %{
        "again" => %Result{mutant_id: "again", status: :killed, kill_kind: :assertion},
        "survived" => %Result{mutant_id: "survived", status: :survived},
        "unproven" => %Result{mutant_id: "unproven", status: :unproven},
        "error" => error,
        "timeout" => %Result{mutant_id: "timeout", status: :killed, kill_kind: :timeout},
        "pending" => %Result{mutant_id: "pending", status: :pending}
      }

      outcome = Verify.outcome(held, again)

      assert [%Result{mutant_id: "again", verified: true, reused_from: "run-1"}] =
               outcome.verified

      assert outcome.errors == [error]
      # Killed only by a timeout is no verification: the verification's timeout is the
      # killing test's alone, tighter than the mutant's own job (HOL-610, review B1).
      assert outcome.failed == ~w(survived unproven timeout)
      # Not run (the budget was spent) is not a failed verification.
      assert outcome.unrun == ~w(pending unrun)
    end

    test "a verified kill carries what this build's verification saw" do
      cached = kill("k", @a)
      killer = ref(@b)

      again = %Result{
        mutant_id: "k",
        status: :killed,
        kill_kind: :exception,
        test_lane: :integration,
        killed_by: killer,
        tests: [killer],
        control: :passed,
        reason: "now",
        duration_ms: 42,
        worker: 2,
        signals: ["SIGKILL"],
        selection: :verify
      }

      assert %{verified: [verified]} = Verify.outcome([{cached, [@a]}], %{"k" => again})
      assert verified.kill_kind == :exception
      assert verified.test_lane == :integration
      assert verified.killed_by == killer
      assert verified.control == :passed
      assert verified.reason == "now"
      assert verified.worker == 2
      assert verified.signals == ["SIGKILL"]
      # Still the cached result: never written back, and its selection as recorded.
      assert verified.reused_from == "run-1"
      assert verified.selection == cached.selection
      assert verified.tests == cached.tests
      assert verified.verified
    end
  end

  test "counts/2 says how many were verified, measured fresh, failed and errors" do
    split = %{
      kept: [result("s", :survived)],
      held: [],
      fresh: [{kill("t", @a, :timeout), :timeout}, {kill("g", @gone), :missing}]
    }

    outcome = %{
      verified: [kill("v", @a)],
      errors: [result("e", :harness_error)],
      failed: ["f"],
      unrun: ["u"]
    }

    assert Verify.counts(split, outcome) == %{verified: 1, remeasured: 4, failed: 2, errors: 1}
    # A mutant whose fresh measure could not run (its tests' baseline failed) counts as an
    # error only (review round 2, F2).
    assert Verify.counts(split, outcome, ~w(f u)) ==
             %{verified: 1, remeasured: 2, failed: 1, errors: 3}

    assert Verify.none() == %{verified: 0, remeasured: 0, failed: 0, errors: 0}
  end
end
