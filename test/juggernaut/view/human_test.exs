defmodule Juggernaut.View.HumanTest do
  use Juggernaut.UnitCase, async: true

  import Juggernaut.Golden

  alias Juggernaut.Fixtures
  alias Juggernaut.Summary
  alias Juggernaut.View.Human

  @opts [sources: Fixtures.sources(), test_files: Fixtures.test_files()]

  defp run(opts \\ []), do: Fixtures.run(Keyword.merge([version: "0.0.0-test"], opts))

  defp text(iodata), do: IO.iodata_to_binary(iodata)

  test "matches the golden output" do
    assert_golden("human.txt", Human.render(run(), @opts))
  end

  test "matches the golden coloured output" do
    assert_golden("human.ansi", Human.render(run(), Keyword.put(@opts, :ansi, true)))
  end

  test "has no control sequences without ansi" do
    refute text(Human.render(run(), @opts)) =~ "\e"
  end

  test "shows a survivor's diff, the tests that ran and how to verify" do
    output = text(Human.render(run(), @opts))
    assert output =~ "SURVIVED  Client.backoff/1:integer:0a91c3e"
    assert output =~ "lib/demo/client.ex:106:5 in Demo.Client.backoff/1 (integer:pred)"
    assert output =~ "    -10\n    +9\n"

    assert output =~
             "tests ran: 1, all passed\n    test/demo/client_test.exs:88  test case at line 88  14 ms"

    assert output =~ "nearest miss: test/demo/client_test.exs:88 (ran the mutated code 3 times)"
    assert output =~ "verify: mix juggernaut.check 0a91c3e"
    assert output =~ "NO COVERAGE  Client.retry/2:return_value:5c2d7e1"
    assert output =~ "tests ran: none (no test executes this code)"
  end

  test "the summary names the core patterns that name nothing on a warning row" do
    scope = %{kind: :files, ref: nil, files: [], unmatched_core: ["Gone.*"]}
    output = text(Human.summary(run(scope: scope), @opts))
    assert output =~ "\nWarning   the core pattern Gone.* names no source file under paths"
    refute text(Human.summary(run(), @opts)) =~ "\nWarning"
  end

  test "the summary names the core files that scored no mutant on a warning row" do
    scope = %{kind: :files, ref: nil, files: [], unscored_core: ["lib/s.ex"]}
    output = text(Human.summary(run(scope: scope), @opts))
    assert output =~ "\nWarning   the core file lib/s.ex scored no mutant: it holds no code"

    both = Map.put(scope, :unmatched_core, ["Gone.*"])
    output = text(Human.summary(run(scope: both), @opts))
    assert output =~ ~r/Warning   the core pattern Gone.*\n.*Warning   the core file lib\/s\.ex/s
  end

  test "the summary says what widened the changed scope, or that nothing could be added" do
    widened = fn core ->
      scope = %{kind: :changed, ref: "main", files: [], widened: %{by: ["mix.exs"], core: core}}
      text(Human.summary(run(scope: scope), @opts))
    end

    assert widened.(true) =~ "\nWidened   mix.exs changed, so the changed scope adds the core"

    assert widened.(false) =~
             "\nWarning   mix.exs changed, which can weaken any test, but `core` names no source"

    refute text(Human.summary(run(), @opts)) =~ "\nWidened"
  end

  test "the summary names the changed tests followed by name on a warning row" do
    followed = [%{test: "test/a_test.exs", sources: []}]
    scope = %{kind: :changed, ref: "main", files: [], followed_by_name: followed}
    output = text(Human.summary(run(scope: scope), @opts))

    assert output =~
             "\nWarning   a changed test the coverage index does not know was followed by name"

    assert output =~ "test/a_test.exs by nothing"
  end

  # HOL-320: a coverage index lost to a store moved aside is never silent.
  test "the summary names a coverage index moved aside on a warning row" do
    old = "/p/_build/juggernaut-old-20261207T080000Z/coverage/index.etf"
    scope = %{kind: :full, ref: nil, files: [], index_moved_aside: old}
    output = text(Human.summary(run(scope: scope), @opts))

    assert output =~
             "
Warning   the store was not one this Juggernaut can read or adopt, so it was " <>
               "moved aside with its coverage index, #{old}, which is not used"

    refute text(Human.summary(run(), @opts)) =~ "
Warning"
  end

  test "the summary names a harness error on its own row" do
    output = text(Human.summary(Fixtures.harness_run(1, version: "0.0.0-test"), @opts))
    assert output =~ "\nError     1 mutant hit a harness error, so the run exits 3"
    refute text(Human.summary(run(), @opts)) =~ "\nError"
  end

  test "the summary has the verdict, failed rules, measured timings and labelled reuse" do
    output = text(Human.summary(run(), @opts))

    assert output =~
             "Mutants   6: 2 killed, 1 survived, 1 no coverage, 1 ignored, 0 unproven, 1 pending"

    assert output =~ "Kills     1 assertion, 1 timeout"
    assert output =~ "Score     run 50.0% · core 100.0% (threshold 100)"
    assert output =~ ~r/lib\/demo\/grant.ex\s+100.0%  core/
    assert output =~ "Timings   wall 41.2 s (measured): config 12 ms · plan 210 ms"
    assert output =~ "Reused    1 result (recorded run time 3.0 s; from the recorded durations"

    assert output =~
             "Ignores   new since the base 1a2b3c4: lib/demo/client.ex:130 mutare:ignore[string] log text"

    assert output =~ "Verdict   INCOMPLETE  exit 1"
    assert output =~ "  - changed: lib/demo/client.ex scored 0.0%, threshold 80"
    assert output =~ "  - incomplete: 1 mutant not run"
    refute output =~ "Triage"
  end

  # HOL-597: "none is new" and "nobody looked" must not read the same.
  test "the ignores row says whether the run compared, and with what" do
    passed = text(Human.summary(Fixtures.pass_run(), @opts))
    assert passed =~ "Ignores   none new since 1a2b3c4 (run 20261122T090000Z-0b0b)\n"

    alone = %{run().summary | new_ignores: [], new_ignores_since: nil}
    output = text(Human.summary(run(summary: alone), @opts))
    assert output =~ "Ignores   not compared, so new ignore comments are not known ("
    assert output =~ "the comparison failed (a warning says why)"
  end

  test "the summary counts unproven mutants per file, core files first" do
    output = text(Human.summary(Fixtures.unproven_run(version: "0.0.0-test"), @opts))
    assert output =~ "Mutants   8: 2 killed, 1 survived, 1 no coverage, 1 ignored, 3 unproven\n"

    assert output =~
             "Unproven  3, not scored: lib/demo/grant.ex 2 (core), lib/demo/client.ex 1\n"

    # The core file fails the unproven rule, which says what that means.
    assert output =~
             "  - unproven: lib/demo/grant.ex has core mutants the build left unproven, so no test was " <>
               "shown to catch the code they change
"

    # A run with none still shows the count, so a summary never leaves it out.
    none = text(Human.summary(run(), @opts))
    assert none =~ ~r/^Mutants   \d+: .*, 0 unproven/m
    refute none =~ "Unproven  "
  end

  test "an incomplete run says which rules its unproven mutants could fail" do
    run = run()

    undecided = %{
      rule: :incomplete,
      file: "lib/a.ex",
      mutant_id: nil,
      score: 50.0,
      threshold: 100
    }

    whole = %{undecided | file: nil, score: 75.0, threshold: 80}

    summary = %{
      run.summary
      | failures: [undecided, whole],
        counts: %{run.summary.counts | pending: 0}
    }

    output = text(Human.summary(%{run | summary: summary}, @opts))

    assert output =~
             "  - incomplete: lib/a.ex would score 50.0% if its mutants left unproven by " <>
               "deaths by signal or unrepeated timeout kills had survived, threshold 100
"

    assert output =~ "  - incomplete: the run would score 75.0% if its mutants left unproven"
  end

  test "pages survivors and says how many more there are" do
    output = text(Human.render(run(), Keyword.put(@opts, :per_page, 1)))
    assert output =~ "Survivors (2)"

    assert output =~
             "1 more, see --page 2 (mix juggernaut.survivors --run 20261123T150102Z-7f3a --page 2 --per-page 1)"

    refute output =~ "NO COVERAGE"
  end

  test "a page past the end names the last page instead of showing nothing" do
    output = text(Human.render(run(), Keyword.merge(@opts, page: 9, per_page: 1)))

    assert output =~
             "Page 9 is past the end: 2 survivors fill 2 pages of 1, the last is --page 2 " <>
               "(mix juggernaut.survivors --run 20261123T150102Z-7f3a --page 2 --per-page 1)"

    refute output =~ "SURVIVED"
    refute output =~ "more, see"
  end

  test "a page within the list has no past-the-end note" do
    refute text(Human.render(run(), @opts)) =~ "past the end"
  end

  test "lists a timeout scored as survived" do
    output = text(Human.render(run(), timeouts: :survived))
    assert output =~ "TIMEOUT (scored as survived)  Grant.check/2:boolean:91aa0e2  core"
    assert output =~ "tests ran: 1, 0 passed"
  end

  test "a passing run with nothing to list, claims, other failure rules and no commit" do
    summary = %Summary{
      verdict: :fail,
      exit_code: 1,
      advisory?: true,
      counts: %{mutants: 1, killed: 1},
      failures: [
        %{rule: :core, file: nil, mutant_id: "A.f/1:integer:abc1234", score: 0.0, threshold: 100},
        %{rule: :no_coverage, file: "lib/a.ex", mutant_id: nil, score: nil, threshold: nil},
        %{rule: :changed, file: nil, mutant_id: nil, score: 70.0, threshold: 80},
        %{rule: :empty, file: nil, mutant_id: nil, score: nil, threshold: nil},
        %{rule: :empty, file: "lib/s.ex", mutant_id: nil, score: nil, threshold: nil},
        %{rule: :base, file: nil, mutant_id: nil, score: nil, threshold: nil}
      ],
      new_ignores: [%{"file" => "lib/a.ex", "line" => 3, "prefix" => "juggernaut:ignore"}],
      triage_claims: [
        %{
          "id" => "A.f/1:integer:abc1234",
          "core" => true,
          "acked" => false,
          "state" => "unacked"
        },
        %{
          "id" => "A.g/1:atom:def5678",
          "core" => true,
          "acked" => true,
          "state" => "applies",
          "reason" => "same"
        },
        %{"id" => "A.h/1:atom:aaa1111", "core" => false, "state" => "lapsed"}
      ]
    }

    run = run(summary: summary, results: %{}, commit: nil, env: %{}, lane: :inner)
    output = text(Human.render(run, []))

    refute output =~ "Survivors"
    refute output =~ "Kills"
    refute output =~ "Reused"
    refute output =~ "Lanes"
    refute output =~ "commit"
    assert output =~ "inner lane (advisory)"
    assert output =~ "Ignores   new: lib/a.ex:3 juggernaut:ignore\n"
    assert output =~ "  - core: A.f/1:integer:abc1234 scored 0.0%, threshold 100"
    assert output =~ "  - no_coverage: lib/a.ex has no covering test"
    assert output =~ "  - changed: the run scored 70.0%, threshold 80"
    assert output =~ "  - empty: the run scored no mutant
"
    assert output =~ "  - empty: lib/s.ex is core and scored no mutant
"
    assert output =~ "  - base: the base is HEAD, so the changed scope compared HEAD with itself
"

    assert output =~
             "Triage    A.f/1:integer:abc1234 claimed equivalent, not applied: core, needs a " <>
               "human's --ack; A.g/1:atom:def5678 equivalent (same), acknowledged; " <>
               "A.h/1:atom:aaa1111 claim lapsed (its function changed); the mutant ran"
  end

  test "deaths by signal with a mutant on are counted by signal, and absent when none" do
    summary = %Summary{
      verdict: :pass,
      exit_code: 0,
      counts: %{mutants: 2, killed: 1, unproven: 1},
      signal_deaths: %{"SIGABRT" => 1, "SIGKILL" => 2, "SIGTERM" => 2}
    }

    output = text(Human.summary(run(summary: summary), @opts))
    assert output =~ "Mutants   2: 1 killed, 0 survived, 1 unproven
"

    assert output =~
             "Deaths    5 by signal with a mutant on (2 SIGKILL, 2 SIGTERM, 1 SIGABRT); each " <>
               "mutant was tried once more on a fresh worker
"

    refute text(Human.summary(run(), @opts)) =~ "Deaths"
  end

  test "a clean commit, no actor, a pass and a run without a summary" do
    pass = %Summary{verdict: :pass, exit_code: 0, counts: %{mutants: 0}}

    output =
      text(Human.summary(run(summary: pass, dirty?: false, env: %{}, phases: []), ansi: true))

    assert output =~ "commit 84d4297\e[0m"
    # Killed, survived and unproven are always counted, even at 0 (HOL-182).
    assert output =~ "Mutants   0: 0 killed, 0 survived, 0 unproven\n"
    refute output =~ "dirty"
    refute output =~ "by agent"
    assert output =~ "\e[32m\e[1mPASS"
    assert output =~ "wall 0 ms (measured)\n"

    assert text(Human.summary(run(summary: nil), [])) =~ "Verdict   none (the run did not finish)"
  end

  test "a mutant family without a variant" do
    run = run()

    mutants =
      Enum.map(run.mutants, fn
        %{id: "Grant.check/2:boolean:91aa0e2"} = mutant -> %{mutant | variant: nil}
        mutant -> mutant
      end)

    output = text(Human.render(%{run | mutants: mutants}, timeouts: :survived))
    assert output =~ "in Demo.Grant.check/2 (boolean)
"
  end

  test "weakened tests are named, with the commit whose cached results were not reused" do
    finding = %{
      "kind" => "skip_tag",
      "file" => "test/a_test.exs",
      "detail" => "1 test",
      "commit" => "c0ffee"
    }

    run = Fixtures.run()
    run = %{run | summary: %{run.summary | weakening: [finding]}}

    assert text(Human.summary(run, [])) =~
             "Weakened  skip_tag in test/a_test.exs (1 test) since c0ffee, so cached results " <>
               "of that commit were not reused"

    refute text(Human.summary(Fixtures.run(), [])) =~ "Weakened"
  end

  describe "the Cache line" do
    defp cache_line(miss, written) do
      run = Fixtures.run()

      summary = %{
        run.summary
        | reused: Map.put(run.summary.reused, :miss, miss),
          cache_written: written
      }

      output = text(Human.summary(%{run | summary: summary}, []))

      case Regex.run(~r/^Cache +(.*)$/m, output) do
        [_, line] -> line
        nil -> nil
      end
    end

    @nothing %{written: false, entries: 0, reason: "no new result to record"}

    test "says why nothing was reused and what was missed, then what was written" do
      miss = %{
        globals: "data files changed: personas/chief.md",
        mutants: %{new: 2},
        unkeyed: []
      }

      assert cache_line(miss, %{written: true, entries: 1, reason: nil}) ==
               "nothing reused: data files changed: personas/chief.md; missed: 2 new · wrote 1 result"

      assert cache_line(%{globals: nil, mutants: %{code: 3}, unkeyed: []}, %{
               written: true,
               entries: 3,
               reason: nil
             }) ==
               "missed: 3 code · wrote 3 results"

      assert cache_line(
               %{globals: "nothing has been cached yet", mutants: %{}, unkeyed: []},
               @nothing
             ) ==
               "nothing reused: nothing has been cached yet · wrote nothing: no new result to record"
    end

    test "a run that missed nothing says only what it wrote; one that read no cache, nothing" do
      assert cache_line(%{globals: nil, mutants: %{}, unkeyed: []}, @nothing) ==
               "wrote nothing: no new result to record"

      assert cache_line(nil, nil) == nil
    end

    test "names the path dependencies no key covers" do
      miss = %{globals: nil, mutants: %{new: 2}, unkeyed: ["../../ext/shared", "../../ext/b"]}

      assert cache_line(miss, @nothing) ==
               "missed: 2 new; path dependencies in no key: ../../ext/shared, ../../ext/b" <>
                 " · wrote nothing: no new result to record"

      miss = %{globals: nil, mutants: %{}, unkeyed: ["../../ext/shared"]}

      assert cache_line(miss, @nothing) ==
               "path dependencies in no key: ../../ext/shared · wrote nothing: no new result to record"
    end
  end
end
