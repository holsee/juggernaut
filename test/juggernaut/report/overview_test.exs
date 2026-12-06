defmodule Juggernaut.Report.OverviewTest do
  use Juggernaut.UnitCase, async: true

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
                 threshold_basis: :configured,
                 passed: true
               },
               %{
                 rule: :changed,
                 subject: "lib/demo/client.ex",
                 score: +0.0,
                 threshold: 80,
                 threshold_basis: :recorded,
                 passed: false
               },
               %{rule: :incomplete, subject: "1 mutant not run", passed: false}
             ] = rules
    end

    test "an incomplete failure from unproven mutants keeps the score it would have" do
      run = Fixtures.run()

      undecided = %{
        rule: :incomplete,
        file: "lib/a.ex",
        mutant_id: nil,
        score: 50.0,
        threshold: 100
      }

      rules =
        Overview.rules(
          %{run | summary: %{run.summary | failures: [undecided]}},
          options().thresholds
        )

      assert %{
               rule: :incomplete,
               subject:
                 "lib/a.ex with its mutants left unproven by deaths by signal as survivors",
               score: 50.0,
               threshold: 100,
               threshold_basis: :recorded,
               passed: false
             } = List.last(rules)

      # Under per: :run the failure names no file.
      whole = %{undecided | file: nil}

      rules =
        Overview.rules(%{run | summary: %{run.summary | failures: [whole]}}, options().thresholds)

      assert List.last(rules).subject ==
               "the run with its mutants left unproven by deaths by signal as survivors"
    end

    test "an unproven failure names its core file (HOL-182)" do
      run = Fixtures.run()

      unproven = %{rule: :unproven, file: "lib/a.ex", mutant_id: nil, score: nil, threshold: nil}

      rules =
        Overview.rules(
          %{run | summary: %{run.summary | failures: [unproven]}},
          options().thresholds
        )

      assert %{
               rule: :unproven,
               subject: "lib/a.ex has core mutants the build left unproven",
               score: nil,
               passed: false
             } = List.last(rules)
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
      assert %{rule: :core, passed: false, threshold: 100, threshold_basis: :recorded} = core

      assert %{
               rule: :changed,
               subject: "the run",
               score: 50.0,
               threshold: 80,
               threshold_basis: :configured,
               passed: true
             } = changed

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

    test "follows what the run recorded when the configuration has changed since" do
      # Configured now: judged per run with thresholds of 10; the run judged per file at 80.
      now = View.options!(thresholds: [core: 10, changed: 10, per: :run]).thresholds
      rules = Overview.rules(Fixtures.run(), now)

      assert [
               %{rule: :core, threshold: 10, threshold_basis: :configured, passed: true},
               %{
                 rule: :changed,
                 subject: "lib/demo/client.ex",
                 score: +0.0,
                 threshold: 80,
                 threshold_basis: :recorded,
                 passed: false
               },
               %{rule: :incomplete, passed: false}
             ] = rules

      refute Enum.any?(rules, &(&1.subject == "the run"))
    end

    test "a passing file takes the threshold its sibling's failure recorded" do
      run = Fixtures.run()
      run = %{run | mutants: Enum.map(run.mutants, &%{&1 | core?: false})}
      now = View.options!(thresholds: [changed: 10]).thresholds

      assert [
               %{subject: "lib/demo/client.ex", passed: false, threshold: 80},
               %{
                 subject: "lib/demo/grant.ex",
                 passed: true,
                 threshold: 80,
                 threshold_basis: :recorded
               },
               %{rule: :incomplete}
             ] = Overview.rules(run, now)
    end

    test "a recorded failure for a file without a recorded score still shows" do
      run = Fixtures.run()

      failure = %{
        rule: :changed,
        file: "lib/demo/new.ex",
        mutant_id: nil,
        score: 20.0,
        threshold: 80
      }

      run = %{run | summary: %{run.summary | failures: [failure]}}

      assert [_core, %{subject: "lib/demo/client.ex", passed: true}, new] =
               Overview.rules(run, options().thresholds)

      assert %{subject: "lib/demo/new.ex", score: 20.0, passed: false} = new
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

      assert overview.reused == %{
               results: 1,
               recorded_ms: 3020,
               miss: %{globals: nil, mutants: %{new: 3, code: 1}, unkeyed: []}
             }

      assert overview.wall_ms == 41_230

      assert overview.kill_kinds == [
               %{kind: :assertion, count: 1},
               %{kind: :exception, count: 0},
               %{kind: :timeout, count: 1},
               %{kind: :crash, count: 0},
               %{kind: :boot, count: 0}
             ]

      assert overview.thresholds == %{
               core: %{value: 100, basis: :configured},
               changed: %{value: 80, basis: :recorded},
               per: %{value: :file, basis: :recorded}
             }

      assert overview.compared == false

      assert [%{line: 130, prefix: "mutare:ignore"} | _] =
               Enum.map(overview.new_ignores, &atomize/1)

      assert Enum.map(overview.survivors, & &1.id) == [
               "Client.backoff/1:integer:0a91c3e",
               "Client.retry/2:return_value:5c2d7e1"
             ]

      assert Enum.all?(overview.survivors, &is_nil(&1.new))

      assert overview.integration_only == [
               %{
                 id: "Grant.check/2:relational:4be1c09",
                 hash: "4be1c09",
                 file: "lib/demo/grant.ex",
                 line: 41,
                 function: "Demo.Grant.check/2",
                 family: "relational:>=",
                 core: true,
                 killed_by: "test/demo/grant_test.exs:12"
               }
             ]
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

      assert overview.thresholds == %{
               core: %{value: 100, basis: :configured},
               changed: %{value: 80, basis: :configured},
               per: %{value: :file, basis: :configured}
             }

      assert overview.reused == %{results: 0, recorded_ms: 0}
    end
  end

  defp atomize(map), do: Map.new(map, fn {k, v} -> {String.to_existing_atom(k), v} end)
end
