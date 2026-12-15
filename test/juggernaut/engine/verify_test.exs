defmodule Juggernaut.Engine.VerifyTest do
  @moduledoc """
  The verification of cached kills (`DESIGN.md` §10.10, HOL-610): which reused results a
  gate run measures again, with which killer, and what it counts and marks.
  """
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Engine.Verify
  alias Juggernaut.Mutant
  alias Juggernaut.Result
  alias Juggernaut.Runner.Schedule
  alias Juggernaut.TestRef

  @a {T, :"test a"}
  @b {T, :"test b"}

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

  defp result(id, status), do: %Result{mutant_id: id, status: status}

  defp mutant(id), do: %Mutant{id: id, key: "key-" <> id, switch: 1, file: "lib/x.ex"}

  describe "wanted?/2" do
    test "in any lane but the inner, and only when the run reads the cache" do
      assert Verify.wanted?(%{lane: :gate, verify?: true}, :read_write)
      assert Verify.wanted?(%{lane: :gate, verify?: true}, :read)
      refute Verify.wanted?(%{lane: :inner, verify?: true}, :read)
      refute Verify.wanted?(%{lane: :gate, verify?: true}, :off)
      refute Verify.wanted?(%{lane: :gate, verify?: false}, :read_write)
    end
  end

  test "split/1 holds every kill, a timeout kill too, and keeps the rest" do
    reused = [
      kill("k", @b),
      kill("t", @a, :timeout),
      result("s", :survived),
      result("e", :equivalent),
      result("i", :ignored),
      result("c", :compile_error)
    ]

    split = Verify.split(reused)
    assert Enum.map(split.held, & &1.mutant_id) == ~w(k t)
    assert Enum.map(split.kept, & &1.mutant_id) == ~w(s e i c)
  end

  test "killers/2 names each held kill's killed_by by mutant key; a kill with none names none" do
    held = [kill("k", @b), kill("t", @a, :timeout), kill("c", nil, :crash), kill("gone", @a)]

    assert Verify.killers(held, Enum.map(~w(k t c), &mutant/1)) ==
             %{"key-k" => @b, "key-t" => @a}
  end

  # The closure of review rounds 1 to 3: a held kill's job is the job a fresh plan builds
  # for its mutant when the previous killer is its `killed_by` (`Engine.killers/1`).
  test "a held kill's job equals the fresh plan's job with killed_by as the killer" do
    held = kill("k", @b)
    mutants = [mutant("k"), mutant("o")]

    opts = [
      selections: %{
        "k" => %{selection: :tests, tests: [@a, @b]},
        "o" => %{selection: :tests, tests: [@a]}
      },
      tests: [@a, @b],
      durations: %{@a => 100_000, @b => 900_000},
      killers: %{"key-k" => @a},
      timeout: [multiplier: 2, min_ms: 1_000]
    ]

    hinted = Keyword.update!(opts, :killers, &Map.merge(&1, Verify.killers([held], mutants)))
    fresh = Keyword.put(opts, :killers, %{"key-k" => @b})

    assert Schedule.plan(mutants, hinted) == Schedule.plan(mutants, fresh)

    assert [%{selection: :tests, tests: [@b, @a]} | _] =
             for(job <- Schedule.plan(mutants, hinted).jobs, job.mutant.id == "k", do: job)

    refute Enum.any?(Schedule.plan(mutants, hinted).jobs, &(&1.selection == :verify))
  end

  test "mark/2 marks a kill again of a held mutant, nothing else" do
    held = MapSet.new(~w(k s))
    assert %Result{verified: true} = Verify.mark(result("k", :killed), held)
    assert %Result{verified: false} = Verify.mark(result("s", :survived), held)
    assert %Result{verified: false} = Verify.mark(result("x", :killed), held)
    assert %Result{verified: false} = Verify.mark(result("k", :killed), nil)
  end

  test "counts/2: all held remeasured; verified, failed and errors by the fresh result" do
    held = MapSet.new(~w(v s u h p n))

    results =
      Map.new(
        [
          result("v", :killed),
          result("s", :survived),
          result("u", :unproven),
          result("h", :harness_error),
          result("p", :pending),
          result("x", :survived)
        ],
        &{&1.mutant_id, &1}
      )

    assert Verify.counts(held, results) == %{verified: 1, remeasured: 6, failed: 2, errors: 1}

    assert Verify.counts(MapSet.new(), results) == %{
             verified: 0,
             remeasured: 0,
             failed: 0,
             errors: 0
           }
  end
end
