defmodule Juggernaut.VerdictTest do
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Config
  alias Juggernaut.Mutant
  alias Juggernaut.Result
  alias Juggernaut.Summary
  alias Juggernaut.Verdict

  @moduletag :tmp

  defp config(dir, opts \\ []) do
    File.mkdir_p!(Path.join(dir, "lib"))
    File.write!(Path.join(dir, ".juggernaut.exs"), inspect(opts))
    {:ok, config} = Config.load(dir, %{})
    config
  end

  defp mutant(id, file, core? \\ false), do: %Mutant{id: id, key: id, file: file, core?: core?}

  defp result(id, status, opts \\ []),
    do: struct!(Result, [mutant_id: id, status: status] ++ opts)

  defp summarize(mutants, results, config, opts \\ []) do
    Verdict.summarize(mutants, Map.new(results, &{&1.mutant_id, &1}), config, opts)
  end

  test "a run with every scored mutant killed passes", %{tmp_dir: dir} do
    mutants = [mutant("a", "lib/a.ex", true), mutant("b", "lib/b.ex"), mutant("c", "lib/b.ex")]

    results = [
      result("a", :killed, kill_kind: :assertion),
      result("b", :killed, kill_kind: :exception, reused_from: "run-1", duration_ms: 40),
      result("c", :ignored)
    ]

    summary = summarize(mutants, results, config(dir), wall_ms: 9)

    assert summary.verdict == :pass and summary.exit_code == 0
    assert summary.failures == [] and summary.advisory? == false

    assert summary.score == %{
             run: 100.0,
             core: 100.0,
             files: %{"lib/a.ex" => 100.0, "lib/b.ex" => 100.0}
           }

    assert summary.counts.mutants == 3 and summary.counts.killed == 2
    assert summary.counts.ignored == 1 and summary.counts.reused == 1
    assert summary.kill_kinds == %{assertion: 1, exception: 1, timeout: 0, crash: 0, boot: 0}
    assert summary.reused == %{results: 1, recorded_ms: 40}
    assert summary.wall_ms == 9
  end

  test "one core survivor fails the core rule; a file at the threshold passes",
       %{tmp_dir: dir} do
    core = [mutant("c1", "lib/core.ex", true), mutant("c2", "lib/core.ex", true)]
    other = for i <- 1..5, do: mutant("o#{i}", "lib/other.ex")

    results =
      [result("c1", :killed, kill_kind: :assertion), result("c2", :survived)] ++
        for(i <- 1..4, do: result("o#{i}", :killed, kill_kind: :assertion)) ++
        [result("o5", :survived)]

    summary = summarize(core ++ other, results, config(dir))

    assert summary.verdict == :fail and summary.exit_code == 1
    assert summary.score.core == 50.0 and summary.score.files["lib/other.ex"] == 80.0

    assert summary.failures == [
             %{rule: :core, file: "lib/core.ex", mutant_id: nil, score: 50.0, threshold: 100}
           ]
  end

  # The rule compares the exact score: 39 of 49 is 79.59%, under 80 by less than 1%.
  test "a file just under the threshold fails it", %{tmp_dir: dir} do
    mutants = for i <- 1..49, do: mutant("m#{i}", "lib/a.ex")

    results =
      for(i <- 1..39, do: result("m#{i}", :killed, kill_kind: :assertion)) ++
        for(i <- 40..49, do: result("m#{i}", :survived))

    summary = summarize(mutants, results, config(dir))

    assert summary.failures == [
             %{rule: :changed, file: "lib/a.ex", mutant_id: nil, score: 79.5, threshold: 80}
           ]
  end

  test "per: :file fails each file below the threshold; per: :run only the whole",
       %{tmp_dir: dir} do
    mutants = [mutant("a1", "lib/a.ex"), mutant("a2", "lib/a.ex"), mutant("b1", "lib/b.ex")]
    killed = &result(&1, :killed, kill_kind: :assertion)
    results = [killed.("a1"), result("a2", :no_coverage), killed.("b1")]

    by_file = summarize(mutants, results, config(dir))

    assert by_file.failures == [
             %{rule: :changed, file: "lib/a.ex", mutant_id: nil, score: 50.0, threshold: 80}
           ]

    by_run = summarize(mutants, results, config(dir, thresholds: [per: :run, changed: 60]))
    assert by_run.verdict == :pass and by_run.score.run == 66.6

    by_run = summarize(mutants, results, config(dir, thresholds: [per: :run]))

    assert by_run.failures == [
             %{rule: :changed, file: nil, mutant_id: nil, score: 66.6, threshold: 80}
           ]
  end

  test "no_coverage: :fail fails on every uncovered mutant", %{tmp_dir: dir} do
    mutants = for i <- 1..10, do: mutant("m#{i}", "lib/a.ex")

    results =
      [result("m1", :no_coverage)] ++
        for(i <- 2..10, do: result("m#{i}", :killed, kill_kind: :assertion))

    assert summarize(mutants, results, config(dir)).verdict == :pass

    summary = summarize(mutants, results, config(dir, no_coverage: :fail))

    assert summary.failures == [
             %{rule: :no_coverage, file: "lib/a.ex", mutant_id: "m1", score: nil, threshold: nil}
           ]
  end

  test "timeouts: :survived counts a timeout kill as a survivor", %{tmp_dir: dir} do
    mutants = [mutant("t", "lib/a.ex", true)]
    results = [result("t", :killed, kill_kind: :timeout)]

    killed = summarize(mutants, results, config(dir))
    assert killed.verdict == :pass and killed.timeouts == :killed

    summary = summarize(mutants, results, config(dir, timeouts: :survived))
    assert summary.verdict == :fail and summary.score.core == 0.0
    assert summary.timeouts == :survived
    assert summary.counts.timeout == 1 and summary.kill_kinds.timeout == 1
  end

  test "a kill only an integration test made counts as killed, and apart", %{tmp_dir: dir} do
    mutants = [
      mutant("u", "lib/a.ex", true),
      mutant("i", "lib/a.ex", true),
      mutant("t", "lib/a.ex")
    ]

    results = [
      result("u", :killed, kill_kind: :assertion, test_lane: :unit),
      result("i", :killed, kill_kind: :assertion, test_lane: :integration),
      result("t", :killed, kill_kind: :timeout, test_lane: :integration)
    ]

    summary = summarize(mutants, results, config(dir))
    assert summary.verdict == :pass and summary.score.core == 100.0
    assert summary.counts.killed == 3 and summary.counts.integration_only == 2

    # A timeout scored as survived is no kill, so not an integration-only one either.
    survived = summarize(mutants, results, config(dir, timeouts: :survived))
    assert survived.counts.integration_only == 1
  end

  test "pending mutants make the run incomplete; a missing result is pending",
       %{tmp_dir: dir} do
    mutants = [mutant("a", "lib/a.ex"), mutant("b", "lib/a.ex")]
    summary = summarize(mutants, [result("a", :pending)], config(dir))

    assert summary.verdict == :incomplete and summary.exit_code == 1
    assert summary.counts.pending == 2 and summary.score.run == nil

    assert summary.failures == [
             %{rule: :incomplete, file: nil, mutant_id: nil, score: nil, threshold: nil}
           ]
  end

  test "one pending mutant makes a failing run incomplete", %{tmp_dir: dir} do
    mutants = [mutant("a", "lib/a.ex", true), mutant("b", "lib/a.ex", true)]
    summary = summarize(mutants, [result("a", :survived), result("b", :pending)], config(dir))

    assert summary.verdict == :incomplete and summary.exit_code == 1
    assert Enum.map(summary.failures, & &1.rule) == [:core, :incomplete]
  end

  describe "mutants the build left unproven (HOL-182)" do
    @budget "poison isolation stopped after 32 compiles of the function's mutants"

    defp core_and_other do
      mutants = [
        mutant("a", "lib/a.ex", true),
        mutant("b", "lib/a.ex", true),
        mutant("c", "lib/c.ex", true),
        mutant("d", "lib/d.ex"),
        mutant("e", "lib/d.ex")
      ]

      results = [
        result("a", :killed, kill_kind: :assertion),
        result("b", :unproven, reason: @budget, origin: :build),
        result("c", :killed, kill_kind: :assertion),
        result("d", :killed, kill_kind: :assertion),
        result("e", :unproven, reason: @budget, origin: :build)
      ]

      {mutants, results}
    end

    test "fail the unproven rule for each core file with one, by default", %{tmp_dir: dir} do
      {mutants, results} = core_and_other()
      summary = summarize(mutants, results, config(dir))

      assert summary.verdict == :fail and summary.exit_code == 1
      # Only the core file: lib/d.ex is held to the changed threshold, which it passes.
      assert summary.failures == [
               %{rule: :unproven, file: "lib/a.ex", mutant_id: nil, score: nil, threshold: nil}
             ]

      # Still counted, and not scored: unproven is not compile_error.
      assert summary.counts.unproven == 2 and summary.counts.compile_error == 0
      assert summary.score.core == 100.0 and summary.score.files["lib/a.ex"] == 100.0
      assert :unproven in Summary.rules()
      # Fail-fast reacts only to mutants that ran: the unproven rule fails at the end (D-1).
      refute Verdict.failed_already?(mutants, Map.new(results, &{&1.mutant_id, &1}), config(dir))
    end

    test "only count and warn under unproven: :warn, as before 0.6.0", %{tmp_dir: dir} do
      {mutants, results} = core_and_other()
      config = config(dir, unproven: :warn)
      summary = summarize(mutants, results, config)

      assert summary.verdict == :pass and summary.exit_code == 0 and summary.failures == []
      assert summary.counts.unproven == 2 and summary.counts.mutants == 5
      assert summary.score.core == 100.0 and summary.score.files["lib/a.ex"] == 100.0
      assert :unproven in Summary.count_keys() and not Result.scored?(:unproven)
      refute Verdict.failed_already?(mutants, Map.new(results, &{&1.mutant_id, &1}), config)
    end

    test "come after the score rules, and a core file is named once", %{tmp_dir: dir} do
      mutants = [
        mutant("a", "lib/a.ex", true) | for(i <- 1..3, do: mutant("u#{i}", "lib/a.ex", true))
      ]

      results = [
        result("a", :survived) | for(i <- 1..3, do: result("u#{i}", :unproven, origin: :build))
      ]

      summary = summarize(mutants, results, config(dir))

      assert summary.verdict == :fail

      assert Enum.map(summary.failures, &{&1.rule, &1.file}) == [
               core: "lib/a.ex",
               unproven: "lib/a.ex"
             ]

      # And after no_coverage: the order of Summary.rules/0.
      mutants = [mutant("n", "lib/a.ex", true) | mutants]
      results = [result("n", :no_coverage) | results]
      summary = summarize(mutants, results, config(dir, no_coverage: :fail))

      assert Enum.map(summary.failures, & &1.rule) == [:core, :no_coverage, :unproven]

      assert Summary.rules() |> Enum.filter(&(&1 in [:core, :no_coverage, :unproven])) ==
               [:core, :no_coverage, :unproven]
    end
  end

  describe "mutants left unproven by deaths by signal (F6, HOL-175)" do
    # Two deaths by a signal from outside leave a mutant unproven: unscored, as a mutant
    # cut by the compile budget is, but the run is incomplete when it would fail with them
    # counted as survived (the mirror of failed_already?/3).
    test "make the run incomplete when they would fail it as survivors", %{tmp_dir: dir} do
      mutants = [mutant("a", "lib/a.ex", true), mutant("b", "lib/a.ex", true)]

      results = [
        result("a", :killed, kill_kind: :assertion),
        result("b", :unproven, signals: ["SIGKILL", "SIGKILL"], origin: :signal)
      ]

      summary = summarize(mutants, results, config(dir))

      assert summary.verdict == :incomplete and summary.exit_code == 1
      assert summary.score.core == 100.0 and summary.counts.unproven == 1

      assert summary.failures == [
               %{rule: :incomplete, file: "lib/a.ex", mutant_id: nil, score: 50.0, threshold: 100}
             ]
    end

    # HOL-188 review C-2: a timeout kill whose confirmation passed is undecided the same way.
    test "and a timeout kill that did not repeat make the run incomplete alike",
         %{tmp_dir: dir} do
      mutants = [mutant("a", "lib/a.ex", true), mutant("b", "lib/a.ex", true)]

      results = [
        result("a", :killed, kill_kind: :assertion),
        result("b", :unproven,
          kill_kind: :timeout,
          reason: "the timeout kill did not repeat",
          origin: :timeout
        )
      ]

      summary = summarize(mutants, results, config(dir))

      assert summary.verdict == :incomplete and summary.counts.unproven == 1
      assert summary.counts.killed == 1 and summary.kill_kinds.timeout == 0

      assert summary.failures == [
               %{rule: :incomplete, file: "lib/a.ex", mutant_id: nil, score: 50.0, threshold: 100}
             ]
    end

    test "leave the verdict alone when the run passes with them as survivors",
         %{tmp_dir: dir} do
      mutants = for i <- 1..10, do: mutant("m#{i}", "lib/a.ex")

      results =
        [result("m1", :unproven, signals: ["SIGTERM", "SIGKILL"], origin: :signal)] ++
          for(i <- 2..10, do: result("m#{i}", :killed, kill_kind: :assertion))

      summary = summarize(mutants, results, config(dir))
      assert summary.verdict == :pass and summary.exit_code == 0 and summary.failures == []
    end

    test "leave a run that fails anyway failed, with only its own failures",
         %{tmp_dir: dir} do
      mutants = [mutant("a", "lib/a.ex", true), mutant("b", "lib/b.ex", true)]

      results = [
        result("a", :survived),
        result("b", :unproven, signals: ["SIGKILL", "SIGKILL"], origin: :signal)
      ]

      summary = summarize(mutants, results, config(dir))
      assert summary.verdict == :fail and summary.exit_code == 1
      assert [%{rule: :core, file: "lib/a.ex", score: +0.0}] = summary.failures
    end

    test "under per: :run name the run, not a file", %{tmp_dir: dir} do
      config = config(dir, thresholds: [changed: 80, per: :run])
      mutants = [mutant("a", "lib/a.ex"), mutant("b", "lib/b.ex")]

      results = [
        result("a", :killed, kill_kind: :assertion),
        result("b", :unproven, signals: ["SIGKILL", "SIGKILL"], origin: :signal)
      ]

      summary = summarize(mutants, results, config)
      assert summary.verdict == :incomplete

      assert summary.failures == [
               %{rule: :incomplete, file: nil, mutant_id: nil, score: 50.0, threshold: 80}
             ]
    end

    test "come after the pending mutants' incomplete failure", %{tmp_dir: dir} do
      mutants = [mutant("a", "lib/a.ex", true), mutant("b", "lib/a.ex", true)]

      results = [
        result("a", :pending),
        result("b", :unproven, signals: ["SIGKILL", "SIGKILL"], origin: :signal)
      ]

      summary = summarize(mutants, results, config(dir))
      assert summary.verdict == :incomplete

      assert [%{rule: :incomplete, file: nil}, %{rule: :incomplete, file: "lib/a.ex"}] =
               summary.failures
    end

    test "do not fail the gate already, so --fail-fast runs on", %{tmp_dir: dir} do
      mutants = [mutant("a", "lib/a.ex", true), mutant("b", "lib/a.ex", true)]
      results = %{"b" => result("b", :unproven, signals: ["SIGKILL", "SIGKILL"], origin: :signal)}

      refute Verdict.failed_already?(mutants, results, config(dir))
    end
  end

  # HOL-185: --fail-on-empty fails a run that measured nothing: no mutant scored, a core
  # file planned whole that scored none, or a changed scope whose base is HEAD.
  describe "fail_on_empty" do
    test "fails a run that scored no mutant, and each unscored core file", %{tmp_dir: dir} do
      mutants = [mutant("a", "lib/a.ex", true)]
      opts = [fail_on_empty: true, unscored_core: ["lib/a.ex", "lib/b.ex"]]
      summary = summarize(mutants, [result("a", :ignored)], config(dir), opts)

      assert summary.verdict == :fail and summary.exit_code == 1

      assert summary.failures == [
               %{rule: :empty, file: nil, mutant_id: nil, score: nil, threshold: nil},
               %{rule: :empty, file: "lib/a.ex", mutant_id: nil, score: nil, threshold: nil},
               %{rule: :empty, file: "lib/b.ex", mutant_id: nil, score: nil, threshold: nil}
             ]

      assert summarize([], [], config(dir), fail_on_empty: true).failures == [
               %{rule: :empty, file: nil, mutant_id: nil, score: nil, threshold: nil}
             ]
    end

    test "fails a run whose base is HEAD, even with mutants scored, after the rules",
         %{tmp_dir: dir} do
      mutants = [mutant("a", "lib/a.ex"), mutant("c", "lib/c.ex", true)]
      results = [result("a", :killed, kill_kind: :assertion), result("c", :survived)]
      summary = summarize(mutants, results, config(dir), fail_on_empty: true, base_is_head: true)

      assert summary.verdict == :fail

      assert summary.failures == [
               %{rule: :core, file: "lib/c.ex", mutant_id: nil, score: 0.0, threshold: 100},
               %{rule: :base, file: nil, mutant_id: nil, score: nil, threshold: nil}
             ]
    end

    test "passes a run that scored its mutants and its core", %{tmp_dir: dir} do
      mutants = [mutant("a", "lib/a.ex", true)]
      results = [result("a", :killed, kill_kind: :assertion)]

      summary =
        summarize(mutants, results, config(dir),
          fail_on_empty: true,
          unscored_core: [],
          base_is_head: false
        )

      assert summary.verdict == :pass and summary.failures == []
    end

    test "without it, an empty run passes whatever else is given", %{tmp_dir: dir} do
      opts = [unscored_core: ["lib/a.ex"], base_is_head: true]
      assert summarize([], [], config(dir), opts).verdict == :pass
      assert summarize([], [], config(dir), [fail_on_empty: false] ++ opts).failures == []
    end

    test "an empty failure keeps unproven mutants from making the run incomplete",
         %{tmp_dir: dir} do
      mutants = [mutant("a", "lib/a.ex", true)]
      results = [result("a", :unproven, signals: ["SIGKILL", "SIGKILL"], origin: :signal)]
      summary = summarize(mutants, results, config(dir), fail_on_empty: true)

      assert summary.verdict == :fail
      assert Enum.map(summary.failures, & &1.rule) == [:empty]
    end
  end

  describe "the origin of an unproven mutant decides its rule, not its signals (D-3)" do
    test "one left by timeouts has no signals, and is judged as incomplete", %{tmp_dir: dir} do
      mutants = [mutant("a", "lib/a.ex", true), mutant("b", "lib/a.ex", true)]

      results = [
        result("a", :killed, kill_kind: :assertion),
        result("b", :unproven, reason: "timed out twice", origin: :timeout)
      ]

      summary = summarize(mutants, results, config(dir))

      assert summary.verdict == :incomplete

      assert summary.failures == [
               %{rule: :incomplete, file: "lib/a.ex", mutant_id: nil, score: 50.0, threshold: 100}
             ]
    end

    test "one the build left fails the unproven rule, with signals or not", %{tmp_dir: dir} do
      mutants = [mutant("a", "lib/a.ex", true), mutant("b", "lib/a.ex", true)]

      results = [
        result("a", :killed, kill_kind: :assertion),
        result("b", :unproven, signals: ["SIGKILL"], origin: :build)
      ]

      summary = summarize(mutants, results, config(dir))

      assert summary.verdict == :fail
      assert [%{rule: :unproven, file: "lib/a.ex"}] = summary.failures
    end
  end

  test "deaths by signal are summed by signal over the results", %{tmp_dir: dir} do
    mutants = [mutant("a", "lib/a.ex"), mutant("b", "lib/a.ex"), mutant("c", "lib/a.ex")]

    results = [
      result("a", :survived, signals: ["SIGKILL"]),
      result("b", :unproven, signals: ["SIGKILL", "SIGTERM"], origin: :signal),
      result("c", :killed, kill_kind: :assertion),
      # Reused: its death was an earlier run's.
      result("d", :survived, signals: ["SIGKILL"], reused_from: "run-1")
    ]

    mutants = mutants ++ [mutant("d", "lib/a.ex")]

    assert summarize(mutants, results, config(dir)).signal_deaths ==
             %{"SIGKILL" => 2, "SIGTERM" => 1}
  end

  test "a harness error is exit 3 whatever else failed", %{tmp_dir: dir} do
    mutants = [mutant("a", "lib/a.ex", true), mutant("b", "lib/a.ex"), mutant("c", "lib/a.ex")]
    results = [result("a", :survived), result("b", :harness_error), result("c", :pending)]

    summary = summarize(mutants, results, config(dir))
    assert summary.verdict == :error and summary.exit_code == 3
    assert Enum.map(summary.failures, & &1.rule) == [:core, :incomplete]
  end

  test "the inner lane is advisory with the same exit codes", %{tmp_dir: dir} do
    summary =
      summarize([mutant("a", "lib/a.ex", true)], [result("a", :survived)], config(dir),
        lane: :inner
      )

    assert summary.advisory? and summary.exit_code == 1
  end

  test "scores round down so a score never looks better than it is", %{tmp_dir: dir} do
    mutants = for i <- 1..3, do: mutant("m#{i}", "lib/a.ex")
    killed = &result(&1, :killed, kill_kind: :assertion)
    results = [killed.("m1"), killed.("m2"), result("m3", :survived)]

    assert summarize(mutants, results, config(dir)).score.run == 66.6
  end

  # Found by the Lynx spike: Float.floor(2.4, 1) is 2.3, as it floors the binary value
  # 2.39999..., so from n = 125 an exact one-decimal score was shown 0.1 too low.
  test "a score that is exactly one decimal is shown as it is", %{tmp_dir: dir} do
    mutants = for i <- 1..125, do: mutant("m#{i}", "lib/a.ex")
    results = for i <- 1..125, do: result("m#{i}", if(i <= 3, do: :killed, else: :survived))

    summary = summarize(mutants, results, config(dir))
    assert summary.score.run == 2.4
    assert summary.score.files["lib/a.ex"] == 2.4
    assert Verdict.display({14, 125}) == 11.2
  end

  test "display/1 shows every score of up to 1000 mutants rounded down to one decimal" do
    for n <- 1..1000, k <- 0..n do
      tenths = div(1000 * k, n)
      shown = Verdict.display({k, n})

      assert :erlang.float_to_binary(shown, [:short]) == "#{div(tenths, 10)}.#{rem(tenths, 10)}",
             "#{k}/#{n}"

      assert shown <= k * 100 / n, "#{k}/#{n} looks better than it is"
    end

    assert Verdict.display(nil) == nil
  end

  test "without options the lane is the gate's and the wall clock 0; reuse sums its time",
       %{tmp_dir: dir} do
    mutants = [mutant("a", "lib/a.ex"), mutant("b", "lib/a.ex")]

    results = [
      result("a", :killed, kill_kind: :assertion, reused_from: "run-1", duration_ms: 2),
      result("b", :killed, kill_kind: :assertion, reused_from: "run-1", duration_ms: 3)
    ]

    summary = summarize(mutants, results, config(dir))
    assert summary.advisory? == false and summary.wall_ms == 0
    assert summary.reused == %{results: 2, recorded_ms: 5}
  end

  test "failures come core, changed, no_coverage, incomplete; files in order",
       %{tmp_dir: dir} do
    core = [mutant("c", "lib/core.ex", true)]
    # More files than a small map holds in key order.
    files = for i <- 1..40, do: "lib/f#{String.pad_leading("#{i}", 2, "0")}.ex"
    other = Enum.map(files, &mutant(&1, &1))
    uncovered = [mutant("u", "lib/u.ex"), mutant("p", "lib/u.ex")]

    results =
      [result("c", :survived), result("u", :no_coverage), result("p", :pending)] ++
        Enum.map(files, &result(&1, :survived))

    summary = summarize(core ++ other ++ uncovered, results, config(dir, no_coverage: :fail))

    assert Enum.map(summary.failures, &{&1.rule, &1.file}) ==
             [{:core, "lib/core.ex"}] ++
               Enum.map(files ++ ["lib/u.ex"], &{:changed, &1}) ++
               [{:no_coverage, "lib/u.ex"}, {:incomplete, nil}]
  end

  test "one pending mutant makes the run incomplete; a timeout count is of kills only",
       %{tmp_dir: dir} do
    mutants = [mutant("a", "lib/a.ex"), mutant("b", "lib/a.ex"), mutant("c", "lib/a.ex")]

    results = [
      result("a", :pending),
      result("b", :killed, kill_kind: :assertion),
      result("c", :killed, kill_kind: :timeout)
    ]

    summary = summarize(mutants, results, config(dir))
    assert summary.verdict == :incomplete and summary.exit_code == 1
    assert summary.counts.timeout == 1 and summary.counts.killed == 2
  end

  describe "failed_already?/3" do
    test "a core survivor has failed the gate whatever comes next", %{tmp_dir: dir} do
      config = config(dir)
      mutants = [mutant("a", "lib/core.ex", true), mutant("b", "lib/core.ex", true)]

      refute Verdict.failed_already?(mutants, %{}, config)
      assert Verdict.failed_already?(mutants, %{"a" => result("a", :survived)}, config)
    end

    test "a file fails once its survivors exceed what the threshold allows", %{tmp_dir: dir} do
      config = config(dir)
      mutants = for i <- 1..10, do: mutant("m#{i}", "lib/a.ex")
      survived = fn ids -> Map.new(ids, &{&1, result(&1, :survived)}) end

      refute Verdict.failed_already?(mutants, survived.(~w(m1 m2)), config)
      assert Verdict.failed_already?(mutants, survived.(~w(m1 m2 m3)), config)

      pending = Map.put(survived.(~w(m1 m2)), "m3", result("m3", :pending))
      refute Verdict.failed_already?(mutants, pending, config)
    end
  end
end
