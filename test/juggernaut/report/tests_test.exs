defmodule Juggernaut.Report.TestsTest do
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Fixtures
  alias Juggernaut.Report.Tests
  alias Juggernaut.Result

  test "counts the tests of this run's jobs, leaving reused results out" do
    tests = Tests.build(Fixtures.run())

    assert tests.jobs == 2
    assert tests.reused == 1

    assert [
             %{id: "test/demo/client_test.exs:88", jobs: 1, kills: 0, total_ms: 14},
             %{
               id: "test/demo/grant_test.exs:12",
               jobs: 1,
               kills: 1,
               total_ms: 14,
               kill_mean_ms: 14,
               killed: ["Grant.check/2:relational:4be1c09"],
               name: "test case at line 12",
               file: "test/demo/grant_test.exs",
               line: 12
             }
           ] = tests.tests

    assert Enum.map(tests.never_kill, & &1.id) == ["test/demo/client_test.exs:88"]
    assert Enum.map(tests.slow_killers, & &1.id) == ["test/demo/grant_test.exs:12"]
    refute Map.has_key?(tests, :sole_killers)
  end

  test "kill times are means over the killing jobs; times sum across jobs" do
    run = Fixtures.run()
    [relational, _boolean, backoff | _] = run.mutants
    a = Fixtures.test_ref("grant", 12, outcome: :failed, duration_ms: 40)
    b = Fixtures.test_ref("grant", 30, outcome: :passed, duration_ms: 10)
    c = Fixtures.test_ref("grant", 30, outcome: :failed, duration_ms: 30)

    results =
      run.results
      |> Map.put(relational.id, %Result{
        mutant_id: relational.id,
        status: :killed,
        kill_kind: :assertion,
        selection: :tests,
        tests: [b, a],
        killed_by: a,
        duration_ms: 60
      })
      |> Map.put(backoff.id, %Result{
        mutant_id: backoff.id,
        status: :killed,
        kill_kind: :assertion,
        selection: :suite,
        tests: [c],
        killed_by: c,
        duration_ms: 35
      })

    tests = Tests.build(%{run | results: results})
    by_id = Map.new(tests.tests, &{&1.id, &1})

    assert %{jobs: 1, kills: 1, total_ms: 40, kill_mean_ms: 40} =
             by_id["test/demo/grant_test.exs:12"]

    assert %{jobs: 2, kills: 1, total_ms: 40, kill_ms: 30, kill_mean_ms: 30} =
             by_id["test/demo/grant_test.exs:30"]

    assert tests.never_kill == []

    assert Enum.map(tests.slow_killers, & &1.id) == [
             "test/demo/grant_test.exs:12",
             "test/demo/grant_test.exs:30"
           ]
  end

  test "excluded and skipped tests did not run, so they are not counted" do
    run = Fixtures.run()
    [_r, _b, backoff | _] = run.mutants
    ran = Fixtures.test_ref("client", 88, outcome: :passed, duration_ms: 5)
    excluded = Fixtures.test_ref("client", 90, outcome: :excluded, duration_ms: 7)
    skipped = Fixtures.test_ref("client", 95, outcome: :skipped, duration_ms: 9)

    run = %{
      run
      | results: Map.update!(run.results, backoff.id, &%{&1 | tests: [ran, excluded, skipped]})
    }

    tests = Tests.build(run)
    ids = Enum.map(tests.tests, & &1.id)

    assert ran.id in ids
    refute excluded.id in ids
    refute skipped.id in ids
    assert Enum.map(tests.never_kill, & &1.id) == [ran.id]
    assert %{jobs: 1, total_ms: 5} = Enum.find(tests.tests, &(&1.id == ran.id))
  end

  test "a test without a recorded duration costs nothing" do
    run = Fixtures.run()
    [_r, _b, backoff | _] = run.mutants
    t = Fixtures.test_ref("client", 88, duration_ms: nil)

    run = %{
      run
      | results: Map.update!(run.results, backoff.id, &%{&1 | tests: [t]})
    }

    assert %{total_ms: 0} = Enum.find(Tests.build(run).tests, &(&1.id == t.id))
  end

  test "tests a loop defines on one line are counted apart" do
    tests = Tests.build(Fixtures.loop_run())
    loop = Enum.filter(tests.tests, &(&1.id == "test/demo/loop_test.exs:10"))

    assert [
             %{name: "test refuses a", jobs: 1, kills: 0},
             %{name: "test refuses b", jobs: 1, kills: 1}
           ] = Enum.sort_by(loop, & &1.name)
  end
end
