defmodule Juggernaut.Engine.VerifyTest do
  @moduledoc """
  The verification of cached kills (`DESIGN.md` §10.10, HOL-610): which reused results
  are verified, on which tests, and what each outcome makes of them.
  """
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Engine.Verify
  alias Juggernaut.Mutant
  alias Juggernaut.Result
  alias Juggernaut.TestRef

  @a {T, :"test a"}
  @b {T, :"test b"}
  @gone {T, :"test gone"}
  @opts [
    selections: %{},
    tests: [@a, @b],
    durations: %{@a => 2_000, @b => 3_000},
    killers: %{},
    timeout: [multiplier: 2, min_ms: 1_000]
  ]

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
    test "only in the gate and release lanes, and only when the run reads the cache" do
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

  test "jobs/3 runs each held mutant on its killing tests, selection :verify" do
    held = [{kill("k", @b), [@b]}]
    assert [job] = Verify.jobs(held, [mutant("x"), mutant("k")], @opts)
    assert job.mutant.id == "k"
    assert job.selection == :verify
    assert job.tests == [@b]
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
        selection: :verify
      }

      assert %{verified: [verified]} = Verify.outcome([{cached, [@a]}], %{"k" => again})
      assert verified.kill_kind == :exception
      assert verified.test_lane == :integration
      assert verified.killed_by == killer
      assert verified.control == :passed
      assert verified.reason == "now"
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
    assert Verify.none() == %{verified: 0, remeasured: 0, failed: 0, errors: 0}
  end
end
