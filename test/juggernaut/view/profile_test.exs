defmodule Juggernaut.View.ProfileTest do
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Fixtures
  alias Juggernaut.Result
  alias Juggernaut.View.Profile

  defp text(run), do: :human |> Profile.render(run) |> IO.iodata_to_binary()

  describe "the boot set" do
    @lane %{
      boot_set: 430,
      warm_tried: 400,
      warm_killed: 390,
      warm_ms: 21_500,
      boot_lane: 430,
      strike_killed: 385,
      concurrency: 8,
      reason: "8 at once (430 mutants, a pool of 8): no connection budget is set"
    }

    test "shows how many were killed warm, run in the boot lane and killed by their strike" do
      out = text(Fixtures.run(boot_lane: @lane))

      assert out =~
               "Boot set (recorded)\n  430 mutants: 390 killed on a warm worker (400 tried " <>
                 "there, 21.5 s of job time; a warm kill is a strike, not a verdict), 430 run " <>
                 "in the boot lane, 385 killed there by their strike\n  boot lane: 8 at once"

      assert json(Fixtures.run(boot_lane: @lane))["boot_set"] == %{
               "boot_set" => 430,
               "warm_tried" => 400,
               "warm_killed" => 390,
               "warm_ms" => 21_500,
               "boot_lane" => 430,
               "strike_killed" => 385,
               "concurrency" => 8,
               "reason" => @lane.reason
             }
    end

    test "a run without a boot set says so" do
      assert text(Fixtures.run()) =~
               "Boot set (recorded)\n  none: no mutant ran while the application started"

      assert json(Fixtures.run())["boot_set"] == nil
    end
  end

  defp json(run), do: :json |> Profile.render(run) |> IO.iodata_to_binary() |> Jason.decode!()

  # The fixture run plus `specs` jobs `{selection, duration_ms, worker}`, each in its own
  # function of Demo.Client and each running its own test (test file `t<i>`).
  defp with_jobs(specs) do
    run = Fixtures.run()
    template = Enum.find(run.mutants, &(&1.id == "Client.backoff/1:integer:0a91c3e"))

    extra =
      specs
      |> Enum.with_index(1)
      |> Enum.map(fn {{selection, ms, worker}, i} ->
        id = "Client.f#{rem(i, 2)}/1:integer:#{String.pad_leading(Integer.to_string(i), 7, "0")}"
        test = Fixtures.test_ref("t#{i}", 10, duration_ms: ms - 1)
        mutant = %{template | id: id, function: {:"f#{rem(i, 2)}", 1}}

        result = %Result{
          mutant_id: id,
          status: :survived,
          selection: selection,
          tests: [test],
          duration_ms: ms,
          worker: worker
        }

        {mutant, result}
      end)

    %{
      run
      | mutants: run.mutants ++ Enum.map(extra, &elem(&1, 0)),
        results: Map.merge(run.results, Map.new(extra, fn {m, r} -> {m.id, r} end))
    }
  end

  describe "boot-lane jobs by part" do
    test "each stage of the mutant's boot, the control boots and the rest" do
      run = with_jobs([{:boot, 10_000, :boot}, {:boot, 20_000, :boot}, {:tests, 50, 1}])

      [a, b] =
        for({_id, %Result{selection: :boot} = r} <- run.results, do: r)
        |> Enum.sort_by(& &1.duration_ms)

      boot = %{project: 900, setup: 1_000, start: 2_000, tests: 3_000, ready: 10}

      run = %{
        run
        | results:
            run.results
            |> Map.put(a.mutant_id, %{a | boots: [boot]})
            |> Map.put(b.mutant_id, %{b | boots: [%{boot | tests: 5_000}, %{boot | start: 1_000}]})
      }

      parts = Map.new(Profile.profile(run).boot_parts, &{&1.part, &1})

      assert Map.keys(parts) -- ~w(project setup start tests ready) == [
               "control boot",
               "tests and waits"
             ]

      assert %{jobs: 2, p50: 3_000, max: 5_000, total: 8_000} = parts["tests"]
      assert %{jobs: 1, total: 5_010} = parts["control boot"]
      # The rest: 10 000 - 6 010, and 20 000 - 8 010 - 5 010; project ran before the job.
      assert %{jobs: 2, p50: 3_990, max: 6_980, total: 10_970} = parts["tests and waits"]

      assert text(run) =~
               ~r/Boot-lane jobs by part .*
  part +jobs +p50.*
  project +2 /

      assert hd(json(run)["boot_parts"])["part"] == "project"
    end

    test "a run with no recorded boot says so" do
      assert Profile.profile(Fixtures.run()).boot_parts == []
      assert text(Fixtures.run()) =~ "no boot-lane job recorded its boot"
    end
  end

  describe "profile/1" do
    test "percentiles by selection exclude reused results and mutants that ran no job" do
      profile = Profile.profile(Fixtures.run())

      assert [%{selection: :tests, jobs: 2, p50: 18, p90: 31, p99: 31, max: 31, total: 49}] =
               profile.selection

      assert profile.reused == %{
               results: 1,
               recorded_ms: 3020,
               miss: %{globals: nil, mutants: %{new: 3, code: 1}, unkeyed: []}
             }

      assert profile.fallbacks == []
      assert profile.misses == []
    end

    test "test costs, worker shares and recycles grouped by reason" do
      profile = Profile.profile(Fixtures.run())

      assert [
               %{id: "test/demo/client_test.exs:88", jobs: 1, total_ms: 14, kills: 0},
               %{id: "test/demo/grant_test.exs:12", kills: 1}
             ] =
               profile.tests.top

      assert [
               %{worker: 1, jobs: 1, busy_ms: 31, share: 0.1},
               %{worker: 2, jobs: 0, busy_ms: 0},
               %{worker: 3, busy_ms: 18},
               %{worker: 4}
             ] =
               profile.workers

      assert profile.recycles == [
               %{reason: "boot lane", count: 1, workers: [:boot]},
               %{reason: "registered names drifted", count: 1, workers: [2]}
             ]
    end

    test "tests a loop defines on one line are told apart, and only the killer has the kill" do
      profile = Profile.profile(Fixtures.loop_run())
      loop = Enum.filter(profile.tests.top, &(&1.id == "test/demo/loop_test.exs:10"))

      assert [
               %{name: :"test refuses a", jobs: 1, kills: 0, total_ms: 14},
               %{name: :"test refuses b", jobs: 1, kills: 1, total_ms: 14}
             ] = loop

      output = text(Fixtures.loop_run())
      assert output =~ ~r/loop_test\.exs:10 +14 ms +1 job +0 kills +test refuses a\n/
      assert output =~ ~r/loop_test\.exs:10 +14 ms +1 job +1 kill +test refuses b\n/
    end

    test "fallbacks by cause with the functions that caused them, and reconfirmation misses" do
      run =
        with_jobs([
          {:file, 100, 1},
          {:suite, 900, 2},
          {:file, 300, 1},
          {:boot, 2_000, :boot},
          {:reconfirm, 50, 3}
        ])

      # The boot worker's share is of the boot lane phase, not of the mutants phase.
      boot_lane = %Juggernaut.Phase{name: :boot_lane, started_ms: 41_000, duration_ms: 4_000}
      profile = Profile.profile(%{run | phases: run.phases ++ [boot_lane]})

      assert [file, suite, boot] = profile.fallbacks
      assert %{selection: :file, mutants: 2, total_ms: 400} = file
      assert file.functions == [%{function: "Demo.Client.f1/1", mutants: 2, total_ms: 400}]

      assert %{
               selection: :suite,
               mutants: 1,
               total_ms: 900,
               functions: [%{function: "Demo.Client.f0/1"}]
             } = suite

      assert boot.cause =~ "boot lane"
      assert profile.misses == ["Client.f1/1:integer:0000005"]

      assert Enum.map(profile.selection, & &1.selection) == [
               :tests,
               :file,
               :suite,
               :boot,
               :reconfirm
             ]

      assert List.last(profile.workers) == %{worker: :boot, jobs: 1, busy_ms: 2_000, share: 50.0}
    end

    test "stats/1 uses nearest rank" do
      assert Profile.stats(Enum.to_list(1..100)) == %{
               jobs: 100,
               p50: 50,
               p90: 90,
               p99: 99,
               max: 100,
               total: 5050
             }

      assert Profile.stats([7]) == %{jobs: 1, p50: 7, p90: 7, p99: 7, max: 7, total: 7}
    end
  end

  describe "human" do
    test "shows each section with its basis" do
      output = text(Fixtures.run())
      assert output =~ "Profile of run 20261123T150102Z-7f3a: wall 41.2 s (measured)\n"
      assert output =~ "\nPhases (measured)\n  config     12 ms   0.0%\n"
      assert output =~ "  mutants    24.9 s  60.4%\n"
      assert output =~ "  in no phase: 528 ms, 1.3% (the wall less the phases)\n"

      assert output =~
               "  selection  jobs  p50    p90    p99    max    total\n  tests      2     18 ms  31 ms  31 ms  31 ms  49 ms\n"

      assert output =~ "Fallbacks\n  none: every job ran only the tests that reached its mutant\n"

      assert output =~
               "  test/demo/grant_test.exs:12   14 ms  1 job  1 kill   test case at line 12\n"

      assert output =~ "  worker 1  1 job   31 ms  0.1%\n"
      assert output =~ "  1 × registered names drifted (workers 2)\n"

      assert output =~
               "Reused\n  Reused 1 result (recorded run time 3.0 s; from the recorded durations"

      assert output =~ "Selection misses\n  none found by reconfirmation\n"
    end

    test "names the costliest tests out of how many, fallbacks and misses" do
      run = with_jobs(Enum.map(1..11, &{:file, &1 * 10, 1}) ++ [{:reconfirm, 5, 2}])
      output = text(run)
      assert output =~ "Tests by cost across mutant jobs (measured; 10 costliest of 14)\n"
      assert output =~ "  file: 11 mutants, 660 ms (hits from processes"
      assert output =~ "    Demo.Client.f0/1  5 mutants, 300 ms\n"

      assert output =~
               "  1 survivor killed only when reconfirmed with every covering file:\n  Client.f0/1:integer:0000012\n"
    end

    test "a run that recorded nothing" do
      run = %{Fixtures.run() | phases: [], results: %{}, recycles: [], summary: nil, workers: nil}
      output = text(run)
      assert output =~ "wall unknown (measured)"
      assert output =~ "Phases (measured)\n  none recorded\n"
      assert output =~ "no mutant job ran"
      assert output =~ "no test ran"

      assert output =~
               "Workers (busy time in mutant jobs, share of the mutants phase; boot: of the boot lane's slots)\n  none recorded\n"

      assert output =~ "Recycles\n  none\n"
      assert output =~ "Reused\n  none\n"
    end
  end

  test "json carries the same sections in order" do
    doc = json(Fixtures.run())

    assert Map.keys(doc) |> Enum.sort() ==
             Enum.sort(
               ~w(format kind run_id basis wall_ms phases unphased_ms selection fallbacks tests workers recycles reused selection_misses boot_set boot_parts)
             )

    assert doc["kind"] == "profile"

    assert hd(doc["selection"]) == %{
             "selection" => "tests",
             "jobs" => 2,
             "p50" => 18,
             "p90" => 31,
             "p99" => 31,
             "max" => 31,
             "total" => 49
           }

    assert doc["tests"]["total"] == 2
    assert hd(doc["tests"]["top"])["name"] == "test case at line 88"
    assert doc["reused"]["basis"] == "recorded durations of the reused results"

    assert Enum.at(doc["workers"], 1) == %{
             "worker" => 2,
             "jobs" => 0,
             "busy_ms" => 0,
             "share" => 0.0
           }

    fallback = with_jobs([{:suite, 10, 1}]) |> json() |> Map.fetch!("fallbacks") |> hd()

    assert fallback["functions"] == [
             %{"function" => "Demo.Client.f1/1", "mutants" => 1, "total_ms" => 10}
           ]
  end
end
