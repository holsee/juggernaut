defmodule Juggernaut.Report.OverviewTest do
  use ExUnit.Case, async: true

  alias Juggernaut.Fixtures
  alias Juggernaut.Report.Overview
  alias Juggernaut.View

  defp options(opts \\ []), do: View.options!(opts)

  describe "new_survivor_keys/3" do
    test "is nil without a previous run" do
      assert Overview.new_survivor_keys(Fixtures.run(), nil, options()) == nil
    end

    test "holds the survivors the previous run did not list as survivors" do
      later = Fixtures.later_run()
      keys = Overview.new_survivor_keys(later, Fixtures.run(), options())

      [relational | _] = later.mutants
      added = List.last(later.mutants)
      assert keys == MapSet.new([relational.key, added.key])
    end

    test "scores timeouts as configured on both sides" do
      run = Fixtures.run()
      [_relational, boolean, backoff | _] = run.mutants
      later = Fixtures.later_run()
      later = %{later | mutants: Enum.reject(later.mutants, &(&1.id == boolean.id))}

      # Read backwards: which survivors of `run` the later run did not have.
      assert Overview.new_survivor_keys(run, later, options()) == MapSet.new([backoff.key])

      assert Overview.new_survivor_keys(run, later, options(timeouts: :survived)) ==
               MapSet.new([boolean.key, backoff.key])
    end
  end

  describe "rules/2" do
    test "the core rule, the changed rule per non-core file and the incomplete failure" do
      rules = Overview.rules(Fixtures.run(), options().thresholds)

      assert [
               %{
                 rule: :core,
                 subject: "core (1 file)",
                 score: 100.0,
                 threshold: 100,
                 passed: true
               },
               %{
                 rule: :changed,
                 subject: "lib/demo/client.ex",
                 score: +0.0,
                 threshold: 80,
                 passed: false
               },
               %{rule: :incomplete, subject: "1 mutant not run", passed: false}
             ] = rules
    end

    test "a core failure fails the core rule; per run judges the run" do
      run = Fixtures.run()

      summary = %{
        run.summary
        | failures: [
            %{rule: :core, file: nil, mutant_id: "x", score: 50.0, threshold: 100},
            %{
              rule: :no_coverage,
              file: nil,
              mutant_id: "Client.retry/2:x:1",
              score: nil,
              threshold: nil
            }
          ]
      }

      run = %{run | summary: summary}
      rules = Overview.rules(run, View.options!(thresholds: [per: :run]).thresholds)

      assert [core, changed, no_cov] = rules
      assert %{rule: :core, passed: false} = core
      assert %{rule: :changed, subject: "the run", score: 50.0, passed: true} = changed
      assert no_cov.subject == "Client.retry/2:x:1 has no covering test"
      refute no_cov.passed
    end

    test "a run-wide changed failure fails the per-run rule" do
      run = Fixtures.run()

      run = %{
        run
        | summary: %{
            run.summary
            | failures: [%{rule: :changed, file: nil, mutant_id: nil, score: 50.0, threshold: 80}]
          }
      }

      assert [_core, %{subject: "the run", passed: false}] =
               Overview.rules(run, View.options!(thresholds: [per: :run]).thresholds)
    end

    test "no core rule without core mutants, and nothing without a summary" do
      run = Fixtures.run()
      run = %{run | mutants: Enum.map(run.mutants, &%{&1 | core?: false})}

      assert [
               %{rule: :changed, subject: "lib/demo/client.ex"},
               %{rule: :changed, subject: "lib/demo/grant.ex", passed: true} | _
             ] =
               Overview.rules(run, options().thresholds)

      assert Overview.rules(%{run | summary: nil}, options().thresholds) == []
    end
  end

  describe "build/3" do
    test "carries the recorded summary, thresholds and survivors" do
      run = Fixtures.run()
      overview = Overview.build(run, nil, options())

      assert overview.verdict == :incomplete
      assert overview.exit_code == 1
      assert overview.score == %{run: 50.0, core: 100.0}
      assert overview.reused == %{results: 1, recorded_ms: 3020}
      assert overview.wall_ms == 41_230

      assert overview.kill_kinds == [
               %{kind: :assertion, count: 1},
               %{kind: :exception, count: 0},
               %{kind: :timeout, count: 1},
               %{kind: :crash, count: 0},
               %{kind: :boot, count: 0}
             ]

      assert overview.thresholds == %{core: 100, changed: 80, per: :file}
      assert overview.compared == false

      assert [%{line: 130, prefix: "mutare:ignore"} | _] =
               Enum.map(overview.new_ignores, &atomize/1)

      assert Enum.map(overview.survivors, & &1.id) == [
               "Client.backoff/1:integer:0a91c3e",
               "Client.retry/2:return_value:5c2d7e1"
             ]

      assert Enum.all?(overview.survivors, &is_nil(&1.new))
    end

    test "lists new survivors first" do
      later = Fixtures.later_run()
      keys = Overview.new_survivor_keys(later, Fixtures.run(), options())
      overview = Overview.build(later, keys, options())

      assert overview.compared

      assert Enum.map(overview.survivors, &{&1.hash, &1.new, &1.shown}) == [
               {"4be1c09", true, :survived},
               {"9999999", true, :survived},
               {"5c2d7e1", false, :no_coverage}
             ]
    end

    test "a run without a summary has empty figures" do
      overview = Overview.build(%{Fixtures.run() | summary: nil}, nil, options())

      assert overview.verdict == nil
      assert overview.counts == %{}
      assert overview.rules == []
      assert overview.reused == %{results: 0, recorded_ms: 0}
    end
  end

  defp atomize(map), do: Map.new(map, fn {k, v} -> {String.to_existing_atom(k), v} end)
end
