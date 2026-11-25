defmodule Juggernaut.Runner.ScheduleTest do
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Mutant
  alias Juggernaut.Runner.Schedule

  @a {T, :"test a"}
  @b {T, :"test b"}
  @c {T, :"test c"}
  @d {T, :"test d"}
  @timeout [multiplier: 3.0, min_ms: 1_000]

  defp mutant(id), do: %Mutant{id: id, key: "key-" <> id, file: "lib/x.ex"}

  defp opts(overrides \\ []) do
    Keyword.merge(
      [
        selections: %{},
        tests: [@a, @b, @c, @d],
        durations: %{@a => 3_000, @b => 1_000, @c => 2_000, @d => 900_000},
        killers: %{},
        timeout: @timeout
      ],
      overrides
    )
  end

  describe "order/3" do
    test "the previous killer runs first, then the cheapest" do
      durations = %{@a => 30, @b => 10, @c => 20}
      assert Schedule.order([@a, @b, @c], durations, @c) == [@c, @b, @a]
      assert Schedule.order([@a, @b, @c], durations, nil) == [@b, @c, @a]
    end

    test "a killer that is not selected changes nothing; unknown durations count as 0" do
      assert Schedule.order([@a, @b, @a], %{@a => 5}, @d) == [@b, @a]
    end
  end

  describe "strike/3" do
    test "a previous killer is the strike when other tests follow it" do
      assert Schedule.strike([@c, @a], @c, :suite) == [@c]
      assert Schedule.strike([@c], @c, :tests) == nil
    end

    test "three or more covering tests strike with the cheapest" do
      assert Schedule.strike([@b, @c, @a], nil, :tests) == [@b]
      assert Schedule.strike([@b, @c], nil, :tests) == nil
    end

    test "a file or suite selection without a killer has no strike" do
      assert Schedule.strike([@b, @c, @a], nil, :file) == nil
      assert Schedule.strike([@b, @c, @a], nil, :suite) == nil
    end
  end

  describe "timeouts/3" do
    test "the test timeout follows the slowest test, the deadline the whole cost" do
      durations = %{@a => 2_000_000, @b => 1_000_000}
      assert Schedule.timeouts([@a, @b], durations, @timeout) == {6_000, 9_000}
    end

    test "fast tests get the minimum, and the deadline is never below the test timeout" do
      assert Schedule.timeouts([@a, @b], %{@a => 10, @b => 10}, @timeout) == {1_000, 1_000}
      assert Schedule.timeouts([], %{}, multiplier: 2.0, min_ms: 250) == {250, 250}
    end

    test "durations round up to whole milliseconds" do
      assert Schedule.cost_ms([@a, @b], %{@a => 1, @b => 1_000}) == 2
      assert Schedule.cost_ms([], %{}) == 0
    end
  end

  test "jobs are queued longest first, ties by mutant id" do
    jobs = [
      %{mutant: mutant("b"), cost_ms: 5},
      %{mutant: mutant("c"), cost_ms: 9},
      %{mutant: mutant("a"), cost_ms: 5}
    ]

    assert Enum.map(Schedule.queue(jobs), & &1.mutant.id) == ["c", "a", "b"]
  end

  test "a plan splits jobs, the boot lane and no coverage, in LPT order" do
    [one, two, boot, none] = Enum.map(~w(one two boot none), &mutant/1)

    selections = %{
      "one" => %{selection: :tests, tests: [@a, @b], reason: nil},
      "two" => %{selection: :suite, tests: :all, reason: "a cast to X"},
      "boot" => %{selection: :boot, tests: :all, reason: "boot"},
      "none" => %{selection: :none, tests: [], reason: "no test runs it"}
    }

    plan =
      Schedule.plan([one, two, boot, none],
        selections: selections,
        tests: [@a, @b, @c, @d],
        durations: %{@a => 3_000, @b => 1_000, @c => 2_000, @d => 900_000},
        killers: %{"key-two" => @a},
        timeout: @timeout
      )

    assert [%{mutant: ^two} = suite, %{mutant: ^one} = tests] = plan.jobs
    assert suite.tests == [@a, @b, @c, @d]
    assert suite.strike == [@a]
    assert suite.cost_ms == 906
    assert suite.reason == "a cast to X"
    assert {suite.timeout_ms, suite.deadline_ms} == {2_700, 2_718}
    assert tests.tests == [@b, @a] and tests.strike == nil and tests.cost_ms == 4
    assert plan.boot == [boot]
    assert plan.no_coverage == [{none, "no test runs it"}]
  end

  test "a boot-set mutant that tests run again also gets a warm-first job with those tests" do
    [tested, suite, alone] = Enum.map(~w(tested suite alone), &mutant/1)
    boot = %{selection: :boot, tests: :all, reason: "boot"}

    selections = %{
      "tested" => Map.put(boot, :warm, %{selection: :tests, tests: [@b, @a, @c], reason: nil}),
      "suite" => Map.put(boot, :warm, %{selection: :suite, tests: :all, reason: "a cast"}),
      "alone" => Map.put(boot, :warm, %{selection: :none, tests: [], reason: "no test runs it"})
    }

    plan = Schedule.plan([tested, suite, alone], opts(selections: selections))

    assert plan.boot == [tested, suite, alone]
    assert [%{mutant: ^suite} = all, %{mutant: ^tested} = warm] = plan.jobs
    assert warm.selection == :warm_first and warm.warm_first == true
    assert warm.tests == [@b, @c, @a] and warm.strike == [@b]
    assert warm.reason =~ "tried first on a warm worker"
    assert all.selection == :warm_first and all.tests == [@b, @c, @a, @d] and all.strike == nil
  end

  test "a job keeps its selection" do
    job = Schedule.job(mutant("x"), %{selection: :file, tests: [@c, @a]}, opts())
    assert job.selection == :file and job.reason == nil and job.tests == [@c, @a]
  end
end
