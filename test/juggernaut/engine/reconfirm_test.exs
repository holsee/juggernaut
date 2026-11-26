defmodule Juggernaut.Engine.ReconfirmTest do
  @moduledoc """
  The reconfirmation of core survivors (`DESIGN.md` §10.8) against scripted workers: which
  mutants are picked, which tests they get, and which results replace the first ones.
  """
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Engine.Reconfirm
  alias Juggernaut.Mutant
  alias Juggernaut.Result
  alias Juggernaut.Runner.Schedule

  @a {T, :"test a"}
  @b {T, :"test b"}
  @k {K, :"test k"}
  @x {X, :"test x"}
  @inventory %{
    @a => %{file: "test/t_test.exs", line: 3, excluded?: false},
    @b => %{file: "test/t_test.exs", line: 7, excluded?: false},
    @k => %{file: "test/k_test.exs", line: 11, excluded?: false},
    @x => %{file: "test/t_test.exs", line: 20, excluded?: true}
  }
  @schedule_opts [
    selections: %{},
    tests: [@a, @b, @k],
    durations: %{},
    killers: %{},
    timeout: [multiplier: 2, min_ms: 1_000]
  ]

  defp mutant(id, file, core?),
    do: %Mutant{
      id: id,
      key: "key-" <> id,
      switch: :erlang.phash2(id, 100) + 1,
      file: file,
      core?: core?
    }

  defp main_job(mutant),
    do: Schedule.job(mutant, %{selection: :tests, tests: [@a], reason: "first"}, @schedule_opts)

  defp plan(mutants) do
    %{
      jobs: Enum.map(mutants, &main_job/1),
      inventory: @inventory,
      schedule_opts: @schedule_opts,
      coverage: %{
        index: %{
          files: %{
            "test/t_test.exs" => %{hit_sources: ["lib/x.ex", "lib/w.ex"]},
            "test/k_test.exs" => %{hit_sources: ["lib/x.ex"]},
            "test/n_test.exs" => %{hit_sources: ["lib/y.ex"]}
          }
        }
      }
    }
  end

  defp result(id, status), do: %Result{mutant_id: id, status: status, reason: "first"}

  defp ran(outcomes) do
    failed = Enum.count(outcomes, &(&1.state == :failed))
    %{status: :ok, outcomes: outcomes, counts: %{failed: failed}, drift: []}
  end

  defp outcome(id, :passed), do: %{id: id, state: :passed, time_us: 1_000, failure: nil}

  defp outcome(id, :failed),
    do: %{
      id: id,
      state: :failed,
      time_us: 1_000,
      failure: %{kind: :error, exception: ExUnit.AssertionError, message: "failed"}
    }

  # Runner options whose worker fails `killer` while a mutant is on, and reports each
  # request and recycle to the test process.
  defp runner_opts(killer) do
    test = self()

    [
      inventory: @inventory,
      control?: true,
      run_job: fn _pid, request, _deadline ->
        tests = Enum.sort(request.only_test_ids)
        send(test, {:request, request.switch, tests})
        fail? = &(request.switch != 0 and &1 == killer)
        {:ok, ran(for id <- tests, do: outcome(id, if(fail?.(id), do: :failed, else: :passed)))}
      end,
      recycle: fn _pid, reason ->
        send(test, {:recycle, reason})
        :ok
      end
    ]
  end

  describe "wanted?/2" do
    test "runs in the gate and release lanes only, when on and dispatch did not stop" do
      assert Reconfirm.wanted?(%{lane: :gate, reconfirm?: true}, nil)
      assert Reconfirm.wanted?(%{lane: :release, reconfirm?: true}, nil)
      refute Reconfirm.wanted?(%{lane: :inner, reconfirm?: true}, nil)
      refute Reconfirm.wanted?(%{lane: :gate, reconfirm?: false}, nil)
      refute Reconfirm.wanted?(%{lane: :gate, reconfirm?: true}, "--max-mutants 3")
      refute Reconfirm.wanted?(%{lane: :release, reconfirm?: true}, "--fail-fast: x")
    end
  end

  describe "candidate?/2" do
    test "only a survivor of a core file is a candidate" do
      core = mutant("a", "lib/x.ex", true)
      other = mutant("b", "lib/x.ex", false)

      assert Reconfirm.candidate?(result("a", :survived), core)
      refute Reconfirm.candidate?(result("b", :survived), other)

      for status <- [:killed, :no_coverage, :pending, :harness_error],
          do: refute(Reconfirm.candidate?(result("a", status), core))

      refute Reconfirm.candidate?(nil, core)
    end
  end

  describe "covering_tests/2" do
    test "every runnable test of each test file whose probe hit the source file, sorted" do
      plan = plan([])

      assert Reconfirm.covering_tests("lib/x.ex", plan) == Enum.sort([@a, @b, @k])
      assert Reconfirm.covering_tests("lib/w.ex", plan) == [@a, @b]
      assert Reconfirm.covering_tests("lib/y.ex", plan) == []
      assert Reconfirm.covering_tests("lib/none.ex", plan) == []
    end
  end

  describe "jobs/2" do
    test "one fresh job per core survivor with covering tests, with the covering tests" do
      survivor = mutant("a", "lib/w.ex", true)
      other = mutant("b", "lib/w.ex", false)
      killed = mutant("c", "lib/w.ex", true)
      uncovered = mutant("d", "lib/y.ex", true)
      plan = plan([survivor, other, killed, uncovered])

      results = %{
        "a" => result("a", :survived),
        "b" => result("b", :survived),
        "c" => result("c", :killed),
        "d" => result("d", :survived)
      }

      assert [job] = Reconfirm.jobs(plan, results)
      assert job.mutant == survivor
      assert job.selection == :reconfirm and job.reason == nil and job.fresh? == true
      assert job.tests == [@a, @b]
    end
  end

  describe "run/4" do
    test "a kill on a fresh worker replaces the survivor's result with a selection miss" do
      survivor = mutant("a", "lib/w.ex", true)
      plan = plan([survivor])

      assert [replaced] =
               Reconfirm.run(plan, [{1, :w1}], %{"a" => result("a", :survived)}, runner_opts(@b))

      assert_received {:recycle, "a fresh worker to reconfirm"}
      switch = survivor.switch
      assert_received {:request, ^switch, [@a, @b]}
      assert %Result{mutant_id: "a", status: :killed, selection: :reconfirm} = replaced
      assert replaced.reason == Reconfirm.miss_reason()
      assert replaced.reason =~ "a selection miss"
      assert replaced.killed_by.id == "test/t_test.exs:7"
    end

    test "a survivor that survives again keeps its first result" do
      plan = plan([mutant("a", "lib/w.ex", true)])

      assert Reconfirm.run(plan, [{1, :w1}], %{"a" => result("a", :survived)}, runner_opts(nil)) ==
               []

      assert_received {:request, _switch, [@a, @b]}
    end

    test "nothing runs when there is no candidate" do
      plan = plan([mutant("a", "lib/w.ex", true), mutant("b", "lib/y.ex", true)])
      results = %{"a" => result("a", :killed), "b" => result("b", :survived)}

      assert Reconfirm.run(plan, [{1, :w1}], results, runner_opts(@a)) == []
      refute_received {:recycle, _reason}
      refute_received {:request, _switch, _tests}
    end
  end

  describe "replacements/1" do
    test "replaces every survivor whose reconfirmation did not survive, by mutant id" do
      failed = %{result("d", :harness_error) | reason: "test fails without the mutant: t:1"}

      again = %{
        "b" => result("b", :killed),
        "a" => result("a", :killed),
        "c" => result("c", :survived),
        "d" => failed
      }

      assert [%{mutant_id: "a"}, %{mutant_id: "b"}, %{mutant_id: "d"}] =
               replaced = Reconfirm.replacements(again)

      {kills, [harness]} = Enum.split(replaced, 2)
      assert Enum.all?(kills, &(&1.reason == Reconfirm.miss_reason() and &1.status == :killed))
      # A harness error is kept with its own reason, never dropped for the survivor.
      assert harness == failed
    end
  end
end
