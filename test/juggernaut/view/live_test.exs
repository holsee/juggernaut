defmodule Juggernaut.View.LiveTest do
  use Juggernaut.UnitCase, async: true

  import Juggernaut.Golden

  alias Juggernaut.Fixtures
  alias Juggernaut.View.Live

  @opts [sources: Fixtures.sources(), test_files: Fixtures.test_files()]

  defp run, do: Fixtures.run(version: "0.0.0-test")

  # Feeds every event of the fixture run; returns the writes of each event, in order.
  defp feed(opts) do
    {writes, _live} =
      run()
      |> Fixtures.events()
      |> Enum.map_reduce(Live.new(opts), fn {t_ms, event}, live ->
        {out, live} = Live.handle(live, event, t_ms)
        {{event, out}, live}
      end)

    writes
  end

  defp to(writes, device) do
    writes
    |> Enum.flat_map(fn {_event, out} -> for {^device, data} <- out, do: data end)
    |> IO.iodata_to_binary()
  end

  describe "not on a terminal" do
    test "matches the golden transcript, stderr then stdout" do
      writes = feed(@opts)
      assert_golden("live.stderr.txt", to(writes, :stderr))
      assert_golden("live.stdout.txt", to(writes, :stdout))
    end

    test "writes no control sequences and one line per phase" do
      writes = feed(@opts)
      refute to(writes, :stderr) =~ "\e"
      refute to(writes, :stdout) =~ "\e"
      assert to(writes, :stderr) =~ "phase compile 3.1 s\n"
      assert to(writes, :stderr) =~ "worker 2 recycled: registered names drifted\n"
      refute to(writes, :stderr) =~ "worker 1 up"

      assert to(writes, :stderr) =~
               "warning: mutare:ignore[integer] suppresses nothing (lib/demo/client.ex:140)\n"
    end

    test "prints each survivor when its mutant finishes, the summary at the end" do
      writes = feed(@opts)

      {{:mutant, mutant, _}, [{:stdout, block}]} =
        Enum.find(writes, &match?({{:mutant, _, %{status: :survived}}, _}, &1))

      assert mutant.id == "Client.backoff/1:integer:0a91c3e"
      assert IO.iodata_to_binary(block) =~ "SURVIVED  Client.backoff/1:integer:0a91c3e"

      {{:run_finished, _}, [{:stdout, summary}]} = List.last(writes)
      assert IO.iodata_to_binary(summary) =~ "Verdict   INCOMPLETE  exit 1"
    end
  end

  describe "a run that ends with harness errors" do
    defp harness_run(n \\ 1), do: Fixtures.harness_run(n, version: "0.0.0-test")

    defp finish(run, opts \\ @opts) do
      {writes, _live} = Live.handle(Live.new(opts), {:run_finished, run}, 41_230)
      writes
    end

    test "names each harness error and its reason on stderr, and still counts the survivors" do
      writes = finish(harness_run())
      assert [{:stdout, summary} | _] = writes
      assert IO.iodata_to_binary(summary) =~ "Verdict   ERROR  exit 3"

      assert to([{:run_finished, writes}], :stderr) == """
             error: 1 mutant hit a harness error, so the run exits 3; this is not a verdict on the tests:
               Client.retry/2:integer:77ab012 at lib/demo/client.ex:122: test fails without the mutant: test/demo/client_test.exs:12 (refused)
             survivors: 1 survived, 1 with no coverage; they are reported as in any run, and the thresholds fail on them too
             category: control; a retry will not help until the cause is fixed
             hint: #{Juggernaut.Error.shared_files_hint()}
             """
    end

    test "lists ten, then says how many more and where every one is" do
      stderr = 12 |> harness_run() |> finish() |> then(&to([{:run_finished, &1}], :stderr))

      assert stderr =~ "error: 12 mutants hit a harness error, so the run exits 3"
      assert length(Regex.scan(~r/^  Client\.retry/m, stderr)) == 10
      assert stderr =~ "  ... and 2 more: not_scored in the agent document lists every one\n"
    end

    test "says the thresholds pass when only the harness errors stand in the way" do
      run = harness_run()
      run = %{run | summary: %{run.summary | failures: []}}
      stderr = to([{:run_finished, finish(run)}], :stderr)
      assert stderr =~ "survivors: 1 survived, 1 with no coverage; the thresholds pass on them\n"
    end

    test "says the thresholds fail on the survivors only for the rules that score them" do
      run = harness_run()

      for {rule, verb} <- [
            core: "fail on them too",
            changed: "fail on them too",
            no_coverage: "fail on them too",
            unproven: "pass on them",
            incomplete: "pass on them"
          ] do
        failure = %{rule: rule, file: "lib/a.ex", mutant_id: nil, score: nil, threshold: nil}
        run = %{run | summary: %{run.summary | failures: [failure]}}
        stderr = to([{:run_finished, finish(run)}], :stderr)
        assert stderr =~ ~r/survivors: 1 survived, 1 with no coverage; [^\n]*#{verb}\n/, "#{rule}"
      end
    end

    test "on a terminal the lines come after the progress line is cleared" do
      assert [{:stderr, "\r\e[2K"}, {:stdout, _summary}, {:stderr, _lines}] =
               finish(harness_run(), Keyword.put(@opts, :tty, true))
    end

    # HOL-177: a control that fails with more than one worker may be tests sharing files.
    test "a failed control with more than one worker hints at one worker, else not" do
      hint = "hint: " <> Juggernaut.Error.shared_files_hint() <> "\n"
      run = harness_run()
      assert to([{:run_finished, finish(%{run | workers: 2})}], :stderr) =~ "fixed\n" <> hint
      refute to([{:run_finished, finish(%{run | workers: 1})}], :stderr) =~ "hint:"

      pool = put_in(run.results["Client.retry/2:integer:77ab012"].reason, "no worker left")
      refute to([{:run_finished, finish(%{pool | workers: 2})}], :stderr) =~ "hint:"
    end

    test "with many errors the count of the rest comes before the survivors and the hint" do
      stderr = 12 |> harness_run() |> finish() |> then(&to([{:run_finished, &1}], :stderr))

      assert stderr =~
               "lists every one\nsurvivors: 1 survived, 1 with no coverage; " <>
                 "they are reported as in any run, and the thresholds fail on them too\n" <>
                 "category: control; a retry will not help until the cause is fixed\n" <>
                 "hint: " <> Juggernaut.Error.shared_files_hint() <> "\n"
    end

    test "one failed control among other harness errors is enough for the hint" do
      run = harness_run(2)
      run = put_in(run.results["Client.retry/2:integer:20000a2"].reason, "no worker left")
      assert to([{:run_finished, finish(%{run | workers: 2})}], :stderr) =~ "\nhint: "
    end

    test "a run with no harness error adds nothing on stderr" do
      assert [{:stdout, _summary}] = finish(run())
    end
  end

  describe "a run that ends with unproven mutants" do
    defp both_run, do: Fixtures.harness_and_unproven_run(version: "0.0.0-test")

    test "counts them per file on stderr, core files first, with a reason each" do
      run = Fixtures.unproven_run(version: "0.0.0-test")
      {writes, _live} = Live.handle(Live.new(@opts), {:run_finished, run}, 41_230)
      assert [{:stdout, _summary}, {:stderr, _lines}] = writes

      budget =
        &"poison isolation stopped after 32 compiles of the function's mutants (#{&1}'s bisect budget): compile error:"

      assert to([{:run_finished, writes}], :stderr) == """
             warning: 3 mutants are unproven: they were not decided, so they are not scored, and no test was shown to catch the code they change:
               lib/demo/grant.ex (core): 2, such as: #{budget.("Demo.Grant.check/2")} lib/demo/grant.ex:7: undefined variable "o"
               lib/demo/client.ex: 1, such as: #{budget.("Demo.Client.retry/2")} lib/demo/client.ex:7: undefined variable "o"
             not_scored in the agent document lists each one with its reason
             """
    end

    test "a file with no recorded reason is named without one; a long reason is cut" do
      run = Fixtures.unproven_run()
      long = String.duplicate("x", 400)

      results =
        Map.new(run.results, fn
          {id, %{status: :unproven} = result} ->
            {id, %{result | reason: if(id =~ "Client", do: nil, else: long <> "\nmore")}}

          other ->
            other
        end)

      # A file is core when any of its unproven mutants is.
      mutants = List.update_at(run.mutants, -1, &%{&1 | core?: false})
      run = %{run | results: results, mutants: mutants}

      assert to([{:run_finished, Live.unproven(run)}], :stderr) =~
               "  lib/demo/grant.ex (core): 2, such as: #{String.duplicate("x", 300)}\n" <>
                 "  lib/demo/client.ex: 1\n"
    end

    test "one unproven mutant is counted as one" do
      run = Fixtures.unproven_run()
      mutants = Enum.reject(run.mutants, &(&1.id =~ "0000b"))
      counts = %{run.summary.counts | unproven: 1, mutants: 6}
      run = %{run | mutants: mutants, summary: %{run.summary | counts: counts}}

      assert to([{:run_finished, Live.unproven(run)}], :stderr) =~
               "warning: 1 mutant is unproven: they were not decided"
    end

    test "after a run's harness errors, its unproven mutants" do
      writes = finish(both_run())
      stderr = to([{:run_finished, writes}], :stderr)

      assert stderr =~
               ~r/\Aerror: 1 mutant hit a harness error.*\nwarning: 2 mutants are unproven/s
    end

    test "a run without one adds nothing, nor one recorded before the status" do
      run = run()
      counts = Map.put(run.summary.counts, :unproven, 0)
      assert [] = Live.unproven(%{run | summary: %{run.summary | counts: counts}})
      assert [] = Live.unproven(run)
    end
  end

  describe "on a terminal" do
    test "redraws one progress line, clearing it before other output" do
      writes = feed(Keyword.put(@opts, :tty, true))
      stderr = to(writes, :stderr)

      assert stderr =~ "\r\e[2Kmutants · 3/6 mutants · 2 killed · 1 survived · 4 workers · 24.0 s"
      refute stderr =~ "phase compile"

      # Counted as the summary counts them: not covered apart from survived.
      assert stderr =~ " · 1 survived · 1 no coverage · "
      refute stderr =~ "2 survived"

      {_event, survivor_writes} =
        Enum.find(writes, &match?({{:mutant, _, %{status: :survived}}, _}, &1))

      assert [{:stderr, "\r\e[2K"}, {:stdout, _block}, {:stderr, _progress}] = survivor_writes
    end

    test "a timeout listed with the survivors still counts as killed, as in the summary" do
      stderr = @opts |> Keyword.merge(tty: true, timeouts: :survived) |> feed() |> to(:stderr)
      assert stderr =~ " · 1 survived · 1 no coverage · "
      refute stderr =~ "2 survived"
    end

    test "clears the line for the summary and draws no progress after it" do
      writes = feed(Keyword.put(@opts, :tty, true))
      assert {{:run_finished, _}, [{:stderr, "\r\e[2K"}, {:stdout, _summary}]} = List.last(writes)
    end

    test "the progress line is faint only with ansi" do
      live = Live.new(tty: true, ansi: true)
      {[{:stderr, out}], _} = Live.handle(live, {:phase_started, :plan}, 5)

      assert IO.iodata_to_binary(out) ==
               "\r\e[2K\e[2mplan · 0/? mutants · 0 killed · 0 survived · 5 ms\e[0m"
    end
  end

  test "progress/1 before the plan and the workers are known" do
    assert Live.progress(Live.new()) == "0/? mutants · 0 killed · 0 survived · 0 ms"
  end

  test "the plan line has no reuse count; the cache line says what it reused" do
    plan = %{mutants: 1, by_file: %{"lib/a.ex" => 1, "lib/b.ex" => 0}, ignored: 3}
    {[{:stderr, line}], _} = Live.handle(Live.new(), {:plan, plan}, 1)
    assert IO.iodata_to_binary(line) == "plan: 1 mutant in 2 files, 3 ignored\n"

    {[{:stderr, line}], _} =
      Live.handle(Live.new(), {:reuse, %{reused: 2, recorded_ms: 3_020}}, 1)

    assert IO.iodata_to_binary(line) == "cache: 2 results reused (3.0 s recorded)\n"

    {[{:stderr, line}], _} = Live.handle(Live.new(), {:reuse, %{reused: 1, recorded_ms: 5}}, 1)
    assert IO.iodata_to_binary(line) == "cache: 1 result reused (5 ms recorded)\n"

    {[{:stderr, line}], _} = Live.handle(Live.new(), {:reuse, %{reused: 0, recorded_ms: 0}}, 1)
    assert IO.iodata_to_binary(line) == "cache: 0 results reused\n"
  end

  test "the boot lane's concurrency and why" do
    live = Live.new()
    lane = %{mutants: 40, concurrency: 8, reason: "8 at once (40 mutants, a pool of 8): why"}
    {[{:stderr, line}], _} = Live.handle(live, {:boot_lane, lane}, 1)
    assert IO.iodata_to_binary(line) == "boot lane: 8 at once (40 mutants, a pool of 8): why\n"
  end

  test "a run without workers, and a warning without a file" do
    run = %{run() | workers: nil}
    {[{:stderr, line}], live} = Live.handle(Live.new(), {:run_started, run}, 0)
    refute IO.iodata_to_binary(line) =~ "worker"
    assert live.workers == nil

    {[{:stderr, warning}], _} = Live.handle(live, {:warning, %{code: :x, message: "careful"}}, 1)
    assert IO.iodata_to_binary(warning) == "warning: careful\n"

    # A warning about a whole file names the file alone.
    whole = %{code: :x, message: "careful", file: ".juggernaut.exs", line: nil}
    {[{:stderr, warning}], _} = Live.handle(live, {:warning, whole}, 1)
    assert IO.iodata_to_binary(warning) == "warning: careful (.juggernaut.exs)\n"

    # One about no file, as a run's own warnings say it, names none.
    none = %{code: :x, message: "careful", file: nil, line: nil}
    {[{:stderr, warning}], _} = Live.handle(live, {:warning, none}, 1)
    assert IO.iodata_to_binary(warning) == "warning: careful\n"

    worker = %{worker: :boot, state: :down, reason: nil, duration_ms: nil}
    assert {[{:stderr, down}], _} = Live.handle(live, {:worker, worker}, 2)
    assert IO.iodata_to_binary(down) == "worker boot down\n"
  end
end
