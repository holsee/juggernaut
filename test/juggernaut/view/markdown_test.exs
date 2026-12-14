defmodule Juggernaut.View.MarkdownTest do
  use Juggernaut.UnitCase, async: true

  import Juggernaut.Golden

  alias Juggernaut.Fixtures
  alias Juggernaut.Summary
  alias Juggernaut.View.Markdown

  defp run(opts \\ []), do: Fixtures.run(Keyword.merge([version: "0.0.0-test"], opts))

  defp text(run, opts \\ []), do: IO.iodata_to_binary(Markdown.render(run, opts))

  test "matches the golden document" do
    assert_golden("summary.md", Markdown.render(run(), []))
  end

  test "a run whose core patterns name nothing says so under the verdict line" do
    scope = %{kind: :files, ref: nil, files: [], unmatched_core: ["lib/biling/**", "Demo.Nope"]}

    assert text(run(scope: scope)) =~
             "\n\n**Warning:** the core patterns `lib/biling/**`, `Demo.Nope` name no source " <>
               "file under paths (less exclude), so the code they mean is held to the changed " <>
               "threshold, not the core one\n\n"

    refute text(run()) =~ "**Warning:**"
  end

  test "a run whose core files scored no mutant says so under the verdict line" do
    scope = %{kind: :files, ref: nil, files: [], unscored_core: ["lib/s.ex", "lib/t.ex"]}

    assert text(run(scope: scope)) =~
             "

**Warning:** the core files `lib/s.ex`, `lib/t.ex` scored no mutant: they " <>
               "hold no code Juggernaut mutates, or every mutant in them was ignored, " <>
               "equivalent, not compiled or unproven, so no test of them was measured

"
  end

  test "a run whose changed scope could not be widened says so under the verdict line" do
    scope = %{kind: :changed, ref: "main", files: [], widened: %{by: ["mix.exs"], core: false}}

    assert text(run(scope: scope)) =~
             "\n\n**Warning:** `mix.exs` changed, which can weaken any test, but `core` names " <>
               "no source file to add to the changed scope, so it tests nothing more: run " <>
               "--full to test such a change\n\n"

    scope = %{scope | widened: %{by: ["mix.exs"], core: true}}

    assert text(run(scope: scope)) =~
             "\n\n**Widened:** `mix.exs` changed, so the changed scope adds the core: a change " <>
               "to test support, config, mix.exs, mix.lock, .juggernaut.exs or .gates.exs can " <>
               "weaken any test without changing a source or test file\n\n"

    refute text(run()) =~ "**Widened:**"
  end

  test "a run that followed changed tests by name says so under the verdict line" do
    followed = [%{test: "test/a_test.exs", sources: ["lib/a.ex"]}]
    scope = %{kind: :changed, ref: "main", files: [], followed_by_name: followed}

    assert text(run(scope: scope)) =~
             "\n\n**Warning:** a changed test the coverage index does not know was followed " <>
               "by name, not only by what it ran: `test/a_test.exs` by `lib/a.ex` (--require-index " <>
               "refuses one whose coverage at the base is lost)\n\n"
  end

  # HOL-320: a coverage index lost to a store moved aside is never silent.
  test "a run that moved a coverage index aside says so under the verdict line" do
    old = "/p/_build/juggernaut-old-20261207T080000Z/coverage/index.etf"
    scope = %{kind: :changed, ref: "main", files: [], index_moved_aside: old}

    assert text(run(scope: scope)) =~
             "

**Warning:** the store was not one this Juggernaut can read or adopt, so " <>
               "it was moved aside with its coverage index, `#{old}`, which is not used"
  end

  test "a run with harness errors says so under the verdict line" do
    output = text(Fixtures.harness_run(1, version: "0.0.0-test"))

    assert output =~
             "\n\n**Error:** 1 mutant hit a harness error, so the run exits 3 (not a verdict on the tests); category: control; a retry will not help until the cause is fixed\n\n"

    refute text(run()) =~ "**Error:**"
  end

  test "counts unproven mutants per file under the table, core files first" do
    output = text(Fixtures.unproven_run(version: "0.0.0-test"))

    assert output =~
             "**Unproven: 3**, not scored, not decided: " <>
               "`lib/demo/grant.ex` 2 (core), `lib/demo/client.ex` 1\n"

    assert output =~
             "- unproven: `lib/demo/grant.ex` has core mutants the build left unproven, so no test was " <>
               "shown to catch the code they change\n"

    # A run with none still shows the count, in the table.
    none = text(run())
    assert none =~ "| No coverage | Unproven |"
    refute none =~ "**Unproven"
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

    summary = %{run.summary | failures: [undecided]}

    assert text(%{run | summary: summary}) =~
             "- incomplete: `lib/a.ex` would score 50.0% if its mutants left unproven by " <>
               "deaths by signal or unrepeated timeout kills had survived, threshold 100
"
  end

  test "has the summary table, failed rules, files, survivors by file and timings" do
    output = text(run())

    assert output =~
             "**Verdict: incomplete** (exit 1) · gate lane · changed vs main (2 files) · commit `84d4297` (dirty)"

    assert output =~
             "| Mutants | Killed | Survived | No coverage | Unproven | Timeouts | Ignored | Pending | Reused | Score | Core |"

    assert output =~ "| 6 | 2 | 1 | 1 | 0 | 1 | 1 | 1 | 1 | 50.0% | 100.0% |"

    assert output =~
             "- changed: `lib/demo/client.ex` scored 0.0%, threshold 80\n- incomplete: 1 mutant not run"

    assert output =~ "| `lib/demo/grant.ex` | 100.0% | 100 | core |"
    assert output =~ "### Survivors (1-2 of 2)\n\n#### `lib/demo/client.ex`"
    assert output =~ "  ```diff\n  @@ -106 +106 @@\n  -10\n  +9\n  ```"

    assert output =~
             "tests ran: `test/demo/client_test.exs:88`; nearest miss `test/demo/client_test.exs:88` (3 hits)"

    assert output =~ "| **wall** | 41230 |"
    assert output =~ "Reused 1 result (recorded run time 3.0 s;"
  end

  # HOL-597
  test "lists the new ignore comments, or says that none is new or that it did not compare" do
    summary = %{run().summary | verdict: :pass}
    ignore = %{"file" => "lib/a.ex", "line" => 3, "prefix" => "mutare:ignore", "filter" => nil}
    ignores = [Map.put(ignore, "reason", nil), Map.put(ignore, "reason", "a *star*")]

    assert text(run(summary: %{summary | new_ignores: ignores})) =~ """
           ### Ignore comments new since the base 1a2b3c4

           - `lib/a.ex:3` `mutare:ignore`
           - `lib/a.ex:3` `mutare:ignore` a \\*star\\*
           """

    assert text(run(summary: %{summary | new_ignores: []})) =~
             "\n\n**Ignore comments:** none new since the base 1a2b3c4\n\n"

    assert text(run(summary: %{summary | new_ignores: [], new_ignores_since: nil})) =~
             "\n\n**Ignore comments:** not compared, so new ignore comments are not known "
  end

  test "pages survivors and says how to see the rest" do
    output = text(run(), per_page: 1)
    assert output =~ "### Survivors (1-1 of 2)"

    assert output =~
             "_1 more, see `mix juggernaut.survivors --run 20261123T150102Z-7f3a --page 2 --per-page 1 --format markdown`._"

    assert text(run(), page: 3, per_page: 1) =~ "### Survivors (none on page 3 of 2)"
  end

  test "a diff holding a code fence gets a longer fence; pipes in cells are escaped" do
    run = run()

    mutants =
      Enum.map(run.mutants, fn
        %{id: "Client.backoff/1:integer:0a91c3e"} = m -> %{m | diff: "-```\n+``\n"}
        m -> m
      end)

    summary = %{run.summary | score: %{run.summary.score | files: %{"lib/a|b.ex" => 1.0}}}
    output = text(%{run | mutants: mutants, summary: summary})
    assert output =~ "  ````diff\n  -```\n  +``\n  ````"
    assert output =~ "| `lib/a\\|b.ex` | 1.0% | 80 |  |"
  end

  test "a passing run without survivors, files, reuse or commit, and other rules" do
    summary = %Summary{
      verdict: :fail,
      exit_code: 1,
      advisory?: true,
      failures: [
        %{rule: :core, file: nil, mutant_id: "A.f/1:integer:abc1234", score: 0.0, threshold: 100},
        %{rule: :no_coverage, file: "lib/a.ex", mutant_id: nil, score: nil, threshold: nil},
        %{rule: :changed, file: nil, mutant_id: nil, score: 70.0, threshold: 80},
        %{rule: :empty, file: nil, mutant_id: nil, score: nil, threshold: nil},
        %{rule: :empty, file: "lib/s.ex", mutant_id: nil, score: nil, threshold: nil},
        %{rule: :base, file: nil, mutant_id: nil, score: nil, threshold: nil}
      ]
    }

    output =
      text(
        run(
          summary: summary,
          results: %{},
          commit: nil,
          lane: :inner,
          scope: %{kind: :full, ref: nil, files: []}
        )
      )

    assert output =~ "**Verdict: fail** (exit 1) · inner lane (advisory) · full\n"
    refute output =~ "### Survivors"
    refute output =~ "### Files"
    refute output =~ "Reused 1"
    assert output =~ "- core: `A.f/1:integer:abc1234` scored 0.0%, threshold 100"
    assert output =~ "- no_coverage: `lib/a.ex` has no covering test"
    assert output =~ "- changed: the run scored 70.0%, threshold 80"
    assert output =~ "- empty: the run scored no mutant
"
    assert output =~ "- empty: `lib/s.ex` is core and scored no mutant
"
    assert output =~ "- base: the base is HEAD, so the changed scope compared HEAD with itself
"

    none = text(run(summary: nil))
    assert none =~ "**No verdict** · gate lane"
    refute none =~ "gnore comments"
    refute none =~ "### Failed rules"
  end

  test "escapes markdown in the scope and shows a family without a variant" do
    run = run(scope: %{kind: :since, ref: "feat_x*", files: []})

    mutants =
      Enum.map(run.mutants, fn
        %{id: "Client.backoff/1:integer:0a91c3e"} = m -> %{m | variant: nil}
        m -> m
      end)

    output = text(%{run | mutants: mutants})
    assert output =~ "since feat\\_x\\*"
    assert output =~ "line 106, `integer` in `Demo.Client.backoff/1`"
  end
end
