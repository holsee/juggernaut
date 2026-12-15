defmodule Juggernaut.Pool.BaselineTest do
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Pool.Baseline

  describe "shards/3" do
    test "longest first, each to the least loaded shard" do
      durations = %{a: 50, b: 40, c: 30, d: 20, e: 10}
      assert Baseline.shards([:e, :d, :c, :b, :a], durations, 2) == [[:a, :d, :e], [:b, :c]]
    end

    test "unknown durations spread evenly in test order" do
      assert Baseline.shards([:a, :b, :c, :d, :e], %{}, 2) == [[:a, :c, :e], [:b, :d]]
    end

    test "with fewer tests than shards, tests repeat so every shard has one" do
      assert Baseline.shards([:a], %{}, 3) == [[:a], [:a], [:a]]
      assert Baseline.shards([:a, :b], %{a: 5}, 3) == [[:a], [:a], [:b]]
    end

    test "no tests: empty shards; duplicates are run once" do
      assert Baseline.shards([], %{}, 2) == [[], []]
      assert Baseline.shards([:a, :a, :b], %{}, 2) == [[:a], [:b]]
    end
  end

  defp result(outcomes, overrides \\ %{}) do
    Map.merge(
      %{
        status: :ok,
        outcomes: outcomes,
        us: 100,
        counts: %{failed: Enum.count(outcomes, &(&1.state == :failed))},
        drift: []
      },
      overrides
    )
  end

  defp passed(id, us \\ 10), do: %{id: id, state: :passed, time_us: us}

  # A fake worker: answers each request with the next reply, telling the test the tests
  # of each job it was asked to run.
  defp fake_worker(replies) do
    test = self()

    spawn_link(fn ->
      Enum.each(replies, fn reply ->
        receive do
          {:"$gen_call", from, {:run, job, deadline}} ->
            send(test, {:asked, Enum.sort(job.only_test_ids)})
            send(test, {:deadline, Enum.sort(job.only_test_ids), deadline})
            GenServer.reply(from, reply)
        end
      end)
    end)
  end

  defp asked_ids do
    receive do
      {:asked, ids} -> [ids | asked_ids()]
    after
      0 -> []
    end
  end

  defp failed(id), do: %{id: id, state: :failed, time_us: 1}

  describe "verdict/1" do
    test "every shard passing gives durations and a summary per shard" do
      results = [
        {1, [:a, :b], {:ok, %{first: result([passed(:a, 7), passed(:b, 9)]), again: nil}}},
        {2, [:a], {:ok, %{first: result([passed(:a, 11)]), again: nil}}}
      ]

      assert {:ok, %{durations: %{a: 11, b: 9}, shards: shards}} = Baseline.verdict(results)

      assert shards == [
               %{worker: 1, tests: 2, us: 100, counts: %{failed: 0}, drift: []},
               %{worker: 2, tests: 1, us: 100, counts: %{failed: 0}, drift: []}
             ]
    end

    test "a test failing again on its worker fails the baseline" do
      results = [
        {1, [:a], {:ok, %{first: result([failed(:a)]), again: result([failed(:a)])}}},
        {2, [:b], {:ok, %{first: result([passed(:b)]), again: nil}}}
      ]

      assert {:error,
              %Juggernaut.Error{type: :infrastructure, message: message, details: details} =
                error} = Baseline.verdict(results)

      assert message == "tests fail with every mutant off: [{1, :a}]"
      assert details.phase == "baseline"
      assert {error.category, error.retry} == {"baseline", false}
    end

    test "failing and flaky tests are listed in worker order, invalid ones as failing" do
      invalid = &%{id: &1, state: :invalid, time_us: 1}

      failing = [
        {1, [:a, :b],
         {:ok, %{first: result([failed(:a)]), again: result([failed(:a), invalid.(:b)])}}},
        {2, [:c], {:ok, %{first: result([failed(:c)]), again: result([failed(:c)])}}}
      ]

      assert {:error, %Juggernaut.Error{message: message, details: details}} =
               Baseline.verdict(failing)

      assert message == "tests fail with every mutant off: [{1, :a}, {1, :b}, {2, :c}]"
      assert details.tests == "[{1, :a}, {1, :b}, {2, :c}]"

      flaky = [
        {1, [:a], {:ok, %{first: result([failed(:a)]), again: result([passed(:a)])}}},
        {2, [:b], {:ok, %{first: result([failed(:b)]), again: result([passed(:b)])}}}
      ]

      assert {:error, %Juggernaut.Error{message: message}} = Baseline.verdict(flaky)
      assert message == "flaky baseline: tests failed, then passed: [{1, :a}, {2, :b}]"
    end

    test "the message names at most 20 failing tests, the details at most 50" do
      ids = Enum.map(1..51, &:"t#{&1}")
      runs = result(Enum.map(ids, &failed/1))
      assert {:error, error} = Baseline.verdict([{1, ids, {:ok, %{first: runs, again: runs}}}])

      detail = Enum.map(ids, &{1, &1})
      assert error.message == "tests fail with every mutant off: " <> inspect(detail, limit: 20)
      assert error.details.tests == inspect(detail, limit: 50)
      refute inspect(detail, limit: 20) == inspect(detail, limit: 21)
      refute inspect(detail, limit: 50) == inspect(detail, limit: 51)
    end

    test "the error says why a test failed, from the run that failed" do
      why = &Map.put(failed(&1), :failure, %{kind: :error, exception: nil, message: &2})

      failing = [
        {1, [:a],
         {:ok, %{first: result([why.(:a, "first")]), again: result([why.(:a, "again")])}}}
      ]

      assert {:error, %Juggernaut.Error{message: message}} = Baseline.verdict(failing)
      assert message == "tests fail with every mutant off: [{1, :a}]; first failure, :a: again"

      flaky = [
        {2, [:a], {:ok, %{first: result([why.(:a, "boom")]), again: result([passed(:a)])}}}
      ]

      assert {:error, %Juggernaut.Error{message: message}} = Baseline.verdict(flaky)

      assert message ==
               "flaky baseline: tests failed, then passed: [{2, :a}]; first failure, :a: boom"
    end

    test "a test that fails, then passes, is a flaky baseline" do
      results = [{2, [:a], {:ok, %{first: result([failed(:a)]), again: result([passed(:a)])}}}]

      # A retry may pass; the hint is the flaky test, which stays flaky.
      assert {:error,
              %Juggernaut.Error{
                message: "flaky baseline: tests failed, then passed: [{2, :a}]",
                category: "baseline",
                retry: true
              }} = Baseline.verdict(results)
    end

    test "a harness error, timeout or dead peer in a shard fails the baseline" do
      for {first, retry} <- [
            {result([], %{status: :harness_error, message: "selected 2 tests, ExUnit reported 1"}),
             false},
            {%{status: :timeout}, true},
            {%{status: :down, reason: "exit_status 3"}, true}
          ] do
        results = [{1, [:a], {:ok, %{first: first, again: nil}}}]

        # A count mismatch repeats; a deadline or a dead peer (a loaded host) may not.
        assert {:error,
                %Juggernaut.Error{
                  message: "the baseline could not run on every worker" <> _,
                  category: "baseline",
                  retry: ^retry
                }} = Baseline.verdict(results)
      end
    end

    test "a worker's infrastructure error is returned as it is" do
      error = Juggernaut.Error.infrastructure("worker 1 failed to boot (setup): no db")
      assert Baseline.verdict([{1, [:a], {:error, error}}]) == {:error, error}
    end

    test "a re-run of failed tests that cannot run fails the baseline" do
      for again <- [
            result([], %{status: :harness_error, message: "selected 1 tests, ExUnit reported 0"}),
            %{status: :timeout},
            %{status: :down, reason: "exit_status 3"}
          ] do
        results = [{1, [:a], {:ok, %{first: result([failed(:a)]), again: again}}}]

        assert {:error,
                %Juggernaut.Error{type: :infrastructure, message: message, details: details}} =
                 Baseline.verdict(results)

        assert message =~ "the baseline could not run on every worker: [{1, :again, "
        assert details.phase == "baseline"
      end
    end

    test "drift on the run that proves a worker fails the baseline" do
      drift = ["registered names drifted: added [:x]", "ETS tables grew: 1 after boot, 2 now"]
      drifted = result([passed({ATest, :t1})], %{drift: drift})
      shard = [{ATest, :t1}, {BTest, :t2}, {ATest, :t3}]
      results = [{2, shard, {:ok, %{first: drifted, again: nil}}}]

      assert {:error,
              %Juggernaut.Error{type: :infrastructure, message: message, details: details}} =
               Baseline.verdict(results)

      # The tests that left the state are named, so it can be found.
      assert message ==
               "the baseline drifts on a fresh worker: worker 2, after the 3 tests of " <>
                 "[ATest, BTest]: registered names drifted: added [:x]; " <>
                 "ETS tables grew: 1 after boot, 2 now"

      assert details.phase == "baseline"
    end

    @leak "registered names drifted: added [:rf_leak], removed []"

    # The shard [A, B, C] drifts twice with `shard_drift`; then A, B and C run alone in turn.
    defp search(
           b_alone,
           c_alone \\ result([passed({CTest, :t3})], %{drift: [@leak]}),
           shard_drift \\ [@leak]
         ) do
      shard = [{ATest, :t1}, {BTest, :t2}, {CTest, :t3}]

      inventory =
        Map.new(shard, fn {module, _} = id -> {id, %{file: "test/#{inspect(module)}.exs"}} end)

      worker =
        fake_worker([
          {:ok,
           result([passed({ATest, :t1}), passed({BTest, :t2}), passed({CTest, :t3})], %{
             drift: shard_drift
           })},
          {:ok,
           result([passed({ATest, :t1}), passed({BTest, :t2}), passed({CTest, :t3})], %{
             drift: shard_drift
           })},
          {:ok, result([passed({ATest, :t1})])},
          {:ok, b_alone},
          {:ok, c_alone}
        ])

      assert {:error, %Juggernaut.Error{message: message}} =
               Baseline.run([{1, worker}], shard, inventory: inventory)

      message
    end

    test "a module whose tests fail alone, where they passed in the shard, is not named (R1)" do
      # What it left on its failure path is even what the shard left.
      b_alone = result([failed({BTest, :t2})], %{drift: [@leak]})
      assert search(b_alone) =~ "test/CTest.exs (CTest) left it: " <> @leak
    end

    test "a test that failed in the shard too does not keep its module from being named" do
      shard = [{ATest, :t1}, {BTest, :t2}]
      inventory = %{{BTest, :t2} => %{file: "test/b_test.exs"}}
      again = result([failed({ATest, :t1}), passed({BTest, :t2})], %{drift: [@leak]})

      worker =
        fake_worker([
          {:ok, again},
          {:ok, again},
          {:ok, result([failed({ATest, :t1})])},
          {:ok, result([passed({BTest, :t2})], %{drift: [@leak]})},
          # The shard's failed test, run once more.
          {:ok, result([failed({ATest, :t1})])}
        ])

      assert {:error, %Juggernaut.Error{message: message}} =
               Baseline.run([{1, worker}], shard, inventory: inventory)

      assert message =~ "test/b_test.exs (BTest) left it: "
    end

    test "what a module left alone shares a name with what the shard left, or only a kind" do
      names = &"registered names drifted: added #{&1}, removed []"
      grew = "processes grew: 1 after boot, 2 now"

      # {alone, shard, a name the shard added, a kind of the shard's}
      for {alone, shard, name?, kind?} <- [
            {[names.("[:b, :a]")], [names.("[:a]")], true, true},
            # Another name of the same kind: only the kind.
            {[names.("[:b]")], [names.("[:a]")], false, true},
            # The same name of another kind is another thing.
            {["named ETS tables drifted: added [:a], removed []"], [names.("[:a]")], false,
             false},
            # The shard added a name: a process leak alone is not of its kind.
            {[grew], [names.("[:a]"), grew], false, false},
            # The shard added no name: no name matches, and the kinds decide.
            {[names.("[:b]")], ["registered names drifted: added [], removed [:x]"], false, true},
            {["new processes (1): #PID<0.1.0> x"], [grew], false, true},
            {["new processes (1): #PID<0.1.0> x"], ["new processes (1): #PID<0.1.0> x"], false,
             true},
            {["ETS tables grew: 1 after boot, 2 now"], [grew], false, false},
            {["named ETS tables drifted: added [:t], removed []"],
             ["ETS tables grew: 1 after boot, 2 now"], false, false},
            {["ETS tables grew: 3 after boot, 4 now"], ["ETS tables grew: 1 after boot, 2 now"],
             false, true},
            {["Logger level and handlers drifted: :info to :debug"],
             ["Logger level and handlers drifted: :info to :warning"], false, true},
            {["Ecto sandbox owners grew: 0 after boot, 1 now"],
             ["Ecto sandbox owners grew: 0 after boot, 2 now"], false, true},
            {["ports grew: 1 after boot, 2 now"], ["ports grew: 1 after boot, 3 now"], false,
             true},
            {["modules loaded from memory drifted: added [], removed [X]"],
             ["modules loaded from memory drifted: added [], removed [Y]"], false, true},
            {["supervision tree drifted at [[:a]]"], ["supervision tree drifted at [[:b]]"],
             false, true},
            {[grew], ["ports grew: 1 after boot, 2 now"], false, false},
            {["something else: 1"], ["something else: 2"], false, false},
            {["something else: 1"], ["something else: 1"], false, true}
          ] do
        assert {Baseline.same_name?(alone, shard), Baseline.same_kind?(alone, shard)} ==
                 {name?, kind?},
               inspect({alone, shard})
      end
    end

    test "a module that left something else than the shard left is not named (R2)" do
      b_alone =
        result([passed({BTest, :t2})], %{
          drift: ["registered names drifted: added [:rf_shared], removed []"]
        })

      assert search(b_alone) =~ "test/CTest.exs (CTest) left it: " <> @leak
    end

    test "a module that left part of what the shard left is named" do
      b_alone =
        result([passed({BTest, :t2})], %{
          drift: ["registered names drifted: added [:other, :rf_leak], removed []"]
        })

      assert search(b_alone) =~ "test/BTest.exs (BTest) left it: "
      assert length(asked_ids()) == 4
    end

    @uniq "registered names drifted: added [:rd_uniq_531], removed []"
    @grew "processes grew: 107 after boot, 108 now"

    test "a module that left a name of its own run, of the shard's kind, is named by kind (R4)" do
      # A process registered under System.unique_integer: another name alone than in the shard.
      b_drift = ["registered names drifted: added [:rd_uniq_1298], removed []", @grew]
      b_alone = result([passed({BTest, :t2})], %{drift: b_drift})
      c_alone = result([passed({CTest, :t3})])

      assert search(b_alone, c_alone, [@uniq, @grew]) =~
               ". Run on a fresh worker one test module at a time, " <>
                 one("test/BTest.exs (BTest)", b_drift)

      # No run more than the search by name: each module once.
      assert length(asked_ids()) == 5
    end

    test "a module that left the shard's very name is named by it before one of its kind (R3)" do
      b_alone =
        result([passed({BTest, :t2})], %{
          drift: ["registered names drifted: added [:rd_uniq_1298], removed []", @grew]
        })

      c_alone = result([passed({CTest, :t3})], %{drift: [@uniq, @grew]})

      assert search(b_alone, c_alone, [@uniq, @grew]) =~
               "test/CTest.exs (CTest) left it: " <> @uniq
    end

    test "a module whose tests fail alone is not named by kind either" do
      b_alone =
        result([failed({BTest, :t2})], %{
          drift: ["registered names drifted: added [:rd_uniq_1298], removed []"]
        })

      message = search(b_alone, result([passed({CTest, :t3})]), [@uniq])
      refute message =~ "(BTest) left"

      assert message =~
               "no module, run alone with no test failing that passed in the shard, left the same state"
    end

    # The shard [A, B, C] drifts twice with `shard_drift`; then each runs alone, passing,
    # with its drift. What follows "one test module at a time, ".
    defp named(shard_drift, a_drift, b_drift, c_drift) do
      shard = [{ATest, :t1}, {BTest, :t2}, {CTest, :t3}]
      inventory = Map.new(shard, fn {m, _} = id -> {id, %{file: "test/#{inspect(m)}.exs"}} end)
      all = result(Enum.map(shard, &passed/1), %{drift: shard_drift})

      worker =
        fake_worker([
          {:ok, all},
          {:ok, all},
          {:ok, result([passed({ATest, :t1})], %{drift: a_drift})},
          {:ok, result([passed({BTest, :t2})], %{drift: b_drift})},
          {:ok, result([passed({CTest, :t3})], %{drift: c_drift})}
        ])

      assert {:error, %Juggernaut.Error{message: message}} =
               Baseline.run([{1, worker}], shard, inventory: inventory)

      assert [_drift, named] =
               String.split(message, ". Run on a fresh worker one test module at a time, ")

      named
    end

    defp names(list), do: "registered names drifted: added [#{list}], removed []"

    # The words for one candidate, and for several (`{file, drift}`, the first 5 shown).
    defp one(file, drift),
      do:
        "a candidate, run alone with its tests passing, left state of the same kind: " <>
          "#{file}: " <> Enum.join(drift, "; ")

    defp several(count, shown, more \\ []) do
      "#{count} candidates, each run alone with its tests passing, left state of the same " <>
        "kind: " <>
        Enum.map_join(shown, " -- ", fn {file, drift} -> "#{file}: " <> Enum.join(drift, "; ") end) <>
        if(more == [], do: "", else: " -- and #{length(more)} more: " <> Enum.join(more, ", "))
    end

    # The words for candidates of which some failed alone as in the shard (`{file, drift}`,
    # the file with what it says of the tests).
    defp failing_one(file, drift),
      do:
        "a candidate, run alone with no test failing that passed in the shard, left state " <>
          "of the same kind: #{file}: " <> Enum.join(drift, "; ")

    @failing ", a test of it failing alone as in the shard"

    # Modules M1Test, M2Test... in a shard that drifts twice with `shard_drift`, then each
    # alone with its drift (`{:fail, drift}`: its test fails alone; `{:both, drift}`: it
    # fails in the shard and alone, and is run once more after the search). What follows
    # "one test module at a time, ", and the number of runs.
    defp alone(shard_drift, drifts) do
      shard = for n <- 1..length(drifts), do: {Module.concat(["M#{n}Test"]), :t}
      inventory = Map.new(shard, fn {m, _} = id -> {id, %{file: "test/#{inspect(m)}.exs"}} end)
      both = for {id, {:both, _drift}} <- Enum.zip(shard, drifts), do: id
      outcomes = Enum.map(shard, &if(&1 in both, do: failed(&1), else: passed(&1)))
      all = result(outcomes, %{drift: shard_drift})

      replies =
        Enum.zip_with(shard, drifts, fn
          id, {failing, drift} when failing in [:fail, :both] ->
            {:ok, result([failed(id)], %{drift: drift})}

          id, drift ->
            {:ok, result([passed(id)], %{drift: drift})}
        end)

      # The shard's failed tests, run once more: they fail again.
      rerun = if both == [], do: [], else: [{:ok, result(Enum.map(both, &failed/1))}]
      worker = fake_worker([{:ok, all}, {:ok, all} | replies ++ rerun])
      # Longest first: the shard keeps the order M1Test, M2Test..., not M1Test, M10Test...
      durations = shard |> Enum.with_index() |> Map.new(fn {id, n} -> {id, 1000 - n} end)

      assert {:error, %Juggernaut.Error{message: message}} =
               Baseline.run([{1, worker}], shard, inventory: inventory, durations: durations)

      assert [_drift, named] =
               String.split(message, ". Run on a fresh worker one test module at a time, ")

      {named, length(asked_ids())}
    end

    @spawned "new processes (1): #PID<0.299.0> started as {:erlang, :apply, 2}, now in " <>
               "{Process, :sleep, 1}, ancestors []"
    @agent "new processes (1): #PID<0.297.0> started as {StarterTest, :\"-test-\", 0}, now " <>
             "in {:gen_server, :loop, 5}, ancestors []"

    test "when the shard added no name, no module left it: each of its kind is a candidate" do
      leak = [@grew, @spawned]

      # N1d: a decoy that leaks alone only, first; M1n: the same after a clean module.
      for {drifts, files} <- [
            {[leak, [], leak], ["test/M1Test.exs (M1Test)", "test/M3Test.exs (M3Test)"]},
            {[[], leak, leak], ["test/M2Test.exs (M2Test)", "test/M3Test.exs (M3Test)"]}
          ] do
        assert {named, 5} = alone(leak, drifts)
        assert named == several(2, Enum.map(files, &{&1, leak}))
      end

      # N6d, M2d: an unnamed agent that a later module stops in the shard.
      assert alone(leak, [[@grew, @agent], [], leak]) ==
               {several(2, [
                  {"test/M1Test.exs (M1Test)", [@grew, @agent]},
                  {"test/M3Test.exs (M3Test)", leak}
                ]), 5}

      # M0: the one leaker is still a candidate, not the module that left it.
      assert alone(leak, [[], leak]) == {one("test/M2Test.exs (M2Test)", leak), 4}
    end

    test "a candidate whose tests fail alone as in the shard is said to (V1, V6)" do
      leak = [@grew, @spawned]

      # V1: the only candidate fails in the shard and alone.
      assert alone(leak, [{:both, leak}, []]) ==
               {failing_one("test/M1Test.exs (M1Test)" <> @failing, leak), 5}

      # V6: its assertion fails before the cleanup that would stop its agent.
      assert alone([@grew, @agent], [[], {:both, [@grew]}]) ==
               {failing_one("test/M2Test.exs (M2Test)" <> @failing, [@grew]), 5}
    end

    test "in a list of candidates, the one whose tests fail alone is marked (V2)" do
      leak = [@grew, @spawned]

      assert {named, 5} = alone(leak, [{:both, leak}, leak])

      assert named ==
               "2 candidates, each run alone with no test failing that passed in the shard, " <>
                 "left state of the same kind: test/M1Test.exs (M1Test)" <>
                 @failing <>
                 ": " <>
                 Enum.join(leak, "; ") <>
                 " -- test/M2Test.exs (M2Test): " <> Enum.join(leak, "; ")
    end

    test "a module whose tests fail alone as in the shard and that left its name left it (V3)" do
      drift = [names(":nf_leak"), @grew]

      assert alone(drift, [[], {:both, drift}]) ==
               {"test/M2Test.exs (M2Test)" <> @failing <> ", left it: " <> Enum.join(drift, "; "),
                5}
    end

    test "a decoy that is the only candidate is worded as one (M4n)" do
      # The real leaker, of a name unique per run, fails alone.
      decoy = [names(":qg_shared"), @grew]

      assert alone([names(":qi_uniq_1234"), @grew], [
               [],
               decoy,
               [],
               {:fail, [names(":qi_uniq_77"), @grew]}
             ]) == {one("test/M2Test.exs (M2Test)", decoy), 6}
    end

    test "the first 5 candidates are shown with what they left, then the others' files" do
      drifts = for n <- 1..30, do: [names(":ag_#{n}_#{1000 + n}"), @grew]
      file = &"test/M#{&1}Test.exs (M#{&1}Test)"
      {named, runs} = alone([names(":ag_x"), @grew], drifts)

      assert named ==
               several(
                 30,
                 for(n <- 1..5, do: {file.(n), Enum.at(drifts, n - 1)}),
                 for(n <- 6..30, do: file.(n))
               )

      assert runs == 32
    end

    test "a candidate past the first 5 whose test fails alone as in the shard is marked too" do
      drifts =
        for(n <- 1..5, do: [names(":ag_#{n}"), @grew]) ++ [{:both, [names(":ag_6"), @grew]}]

      file = &"test/M#{&1}Test.exs (M#{&1}Test)"
      {named, runs} = alone([names(":ag_x"), @grew], drifts)

      assert named ==
               "6 candidates, each run alone with no test failing that passed in the shard, " <>
                 "left state of the same kind: " <>
                 Enum.map_join(1..5, " -- ", fn n ->
                   "#{file.(n)}: " <> Enum.join(Enum.at(drifts, n - 1), "; ")
                 end) <> " -- and 1 more: " <> file.(6) <> @failing

      # Each module once, and the shard's failed test once more.
      assert runs == 9
    end

    test "every module that left a name of the shard's kind is a candidate, not the first (R9)" do
      # A starts a process that B stops in the shard; C leaks under a name unique per run.
      a_drift = [names(":rf_shared"), @grew]
      c_drift = [names(":rd_uniq_1330"), @grew]

      assert named([names(":rd_uniq_402"), @grew], a_drift, [], c_drift) ==
               several(2, [
                 {"test/ATest.exs (ATest)", a_drift},
                 {"test/CTest.exs (CTest)", c_drift}
               ])

      assert length(asked_ids()) == 5
    end

    test "when the shard added a name, a module that added none is no candidate (R13)" do
      # B leaks an unnamed process alone only; C leaks under a name unique per run.
      b_drift = [@grew, "new processes (1): #PID<0.275.0> started as {:erlang, :apply, 2}"]
      c_drift = [names(":rd_uniq_1123"), @grew]
      shard_drift = [names(":rd_uniq_483"), @grew, "new processes (1): x"]

      assert named(shard_drift, [], b_drift, c_drift) == one("test/CTest.exs (CTest)", c_drift)

      # The shard's name alone, and a module with processes only.
      assert named([names(":rd_uniq_483")], [], [@grew], [names(":rd_uniq_1123")]) ==
               one("test/CTest.exs (CTest)", [names(":rd_uniq_1123")])

      # A name of another kind is no candidate either.
      assert named([names(":rd_uniq_483")], [], [], [
               "named ETS tables drifted: added [:t], removed []"
             ]) ==
               "no module, run alone with no test failing that passed in the shard, left the same state"
    end

    test "a module that left state of another kind is not named by kind" do
      b_alone = result([passed({BTest, :t2})], %{drift: ["ports grew: 1 after boot, 2 now"]})
      message = search(b_alone, result([passed({CTest, :t3})]), [@uniq])
      refute message =~ "(BTest) left"

      assert message =~
               "no module, run alone with no test failing that passed in the shard, left the same state"
    end

    test "drift again on the fresh worker names the test files that may leave it (HOL-216)" do
      drift = ["new processes (1): Finch.Pool"]
      inventory = %{{BTest, :t2} => %{file: "test/b_test.exs"}}
      shard = [{ATest, :t1}, {BTest, :t2}, {ATest, :t3}]

      worker =
        fake_worker([
          {:ok, result([], %{drift: drift})},
          {:ok, result([], %{drift: drift})},
          {:ok, result([])},
          {:ok, result([], %{drift: ["new processes (1): Finch.Pool <0.9.0>", "ETS grew"]})}
        ])

      assert {:error, %Juggernaut.Error{message: message}} =
               Baseline.run([{1, worker}], shard, inventory: inventory)

      assert message ==
               "the baseline drifts on a fresh worker: worker 1, after the 3 tests of " <>
                 "[ATest, BTest]: new processes (1): Finch.Pool. Run on a fresh worker one " <>
                 "test module at a time, " <>
                 one("test/b_test.exs (BTest)", [
                   "new processes (1): Finch.Pool <0.9.0>",
                   "ETS grew"
                 ])

      # The modules ran in the shard's order, each alone, once.
      assert [all, all, a, b] = asked_ids()
      assert {a, b} == {[{ATest, :t1}, {ATest, :t3}], [{BTest, :t2}]}
      # Each with the deadline of its own tests.
      assert_received {:deadline, ^a, 120_000}
      assert_received {:deadline, ^b, 60_000}
    end

    test "a module run that says nothing leaves the message as it was" do
      drift = ["registered names drifted: added [:x]"]

      worker =
        fake_worker([
          {:ok, result([], %{drift: drift})},
          {:ok, result([], %{drift: drift})},
          {:ok, %{status: :harness_error, message: "could not load the tests"}}
        ])

      assert {:error, %Juggernaut.Error{message: message}} =
               Baseline.run([{1, worker}], [{ATest, :t1}, {BTest, :t2}])

      assert message ==
               "the baseline drifts on a fresh worker: worker 1, after the 2 tests of " <>
                 "[ATest, BTest]: registered names drifted: added [:x]"
    end

    test "a shard that drifts, then passes on the fresh worker, proves it" do
      drift = ["registered names drifted: added [:x]"]
      worker = fake_worker([{:ok, result([], %{drift: drift})}, {:ok, result([])}])

      assert {:ok, %{shards: [%{worker: 1, drift: ^drift}]}} =
               Baseline.run([{1, worker}], [{ATest, :t1}])

      assert length(asked_ids()) == 2
    end

    test "drift that no module leaves alone says so, and names no file" do
      drift = ["registered names drifted: added [:x]"]

      worker =
        fake_worker([
          {:ok, result([], %{drift: drift})},
          {:ok, result([], %{drift: drift})},
          {:ok, result([])},
          {:ok, result([])}
        ])

      assert {:error, %Juggernaut.Error{message: message}} =
               Baseline.run([{1, worker}], [{ATest, :t1}, {BTest, :t2}])

      assert message ==
               "the baseline drifts on a fresh worker: worker 1, after the 2 tests of " <>
                 "[ATest, BTest]: registered names drifted: added [:x]. Run on a fresh " <>
                 "worker one test module at a time, no module, run alone with no test " <>
                 "failing that passed in the shard, left the same state"
    end

    test "a first run that drifted and recycled the worker is named in the summary" do
      proved = result([passed(:a)], %{recycled_for: ["ETS tables drifted"]})

      assert {:ok, %{shards: [%{worker: 1, drift: ["ETS tables drifted"]}]}} =
               Baseline.verdict([{1, [:a], {:ok, %{first: proved, again: nil}}}])
    end
  end
end
