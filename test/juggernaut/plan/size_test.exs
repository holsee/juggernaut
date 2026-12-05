defmodule Juggernaut.Plan.SizeTest do
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Error
  alias Juggernaut.Mutant
  alias Juggernaut.Plan.Size

  defp inventory(by_file, ignored \\ 0) do
    mutants =
      for {file, n} <- by_file, i <- 1..n//1 do
        %Mutant{id: "#{file}:#{i}", key: "#{file}:#{i}", file: file}
      end

    ignored =
      for i <- 1..ignored//1,
          do: %Mutant{id: "i#{i}", key: "i#{i}", file: "lib/big.ex", ignore: %{reason: "x"}}

    %{mutants: mutants ++ ignored}
  end

  # A history record as `History.record/1` writes it.
  defp record(ran, mutants_ms, opts \\ []) do
    %{
      "error" => opts[:error],
      "counts" => %{
        "killed" => ran,
        "survived" => 0,
        "timeout" => 0,
        "harness_error" => 0,
        "reused" => Keyword.get(opts, :reused, 0)
      },
      "phases" => [
        %{"name" => "prepare", "ms" => 1_000},
        %{"name" => "compile", "ms" => 4_000},
        %{"name" => "pool_boot", "ms" => 5_000},
        %{"name" => "probe", "ms" => 2_000},
        %{"name" => "mutants", "ms" => mutants_ms},
        %{"name" => "report", "ms" => 99_000}
      ]
    }
  end

  test "the default limit is 5,000" do
    assert Size.default_limit() == 5_000
  end

  test "counts the mutants that would run and names the largest files" do
    inventory = inventory([{"lib/a.ex", 2}, {"lib/big.ex", 5}, {"lib/c.ex", 2}], 3)
    assert Size.mutants(inventory) == 9

    assert Size.top_files(inventory, 2) == [
             %{file: "lib/big.ex", mutants: 5},
             %{file: "lib/a.ex", mutants: 2}
           ]
  end

  describe "estimate/2" do
    test "is the p50 wall per job of recent runs times the plan, plus their fixed phases" do
      records = [record(100, 1_000), record(10, 1_000), record(1_000, 1_000)]
      estimate = Size.estimate(records, 1_000)

      # 10 ms, 100 ms and 1 ms per job; fixed 12 s each (report is not fixed cost).
      assert estimate.runs == 3
      assert estimate.per_mutant_ms == %{p50: 10, min: 1, max: 100}
      assert estimate.fixed_ms == 12_000
      assert estimate.wall_ms == %{p50: 22_000, min: 13_000, max: 112_000}
    end

    test "leaves out runs that ran no job, reused everything or ended with an error" do
      records = [
        record(0, 1_000),
        record(50, 1_000, reused: 50),
        record(10, 0),
        record(10, 1_000, error: "worker 1 failed to boot"),
        %{"format" => 1},
        record(4, 1_000)
      ]

      assert %{runs: 1, per_mutant_ms: %{p50: 250}} = Size.estimate(records, 10)
      assert Size.estimate([record(0, 1_000)], 10) == nil
      assert Size.estimate([], 10) == nil
    end

    test "uses the 20 newest runs, the boot lane counted with the jobs" do
      old = for _ <- 1..5, do: record(1, 1_000_000)
      new = for _ <- 1..20, do: record(100, 1_000)

      boot =
        update_in(record(100, 1_000)["phases"], &[%{"name" => "boot_lane", "ms" => 1_000} | &1])

      assert %{runs: 20, per_mutant_ms: %{max: 10}} = Size.estimate(old ++ new, 1)
      assert %{per_mutant_ms: %{p50: 20}} = Size.estimate([boot], 1)
    end

    test "reads as text, and says when there is nothing to estimate from" do
      text = [record(100, 1_000)] |> Size.estimate(1_000) |> Size.estimate_text()
      assert text =~ "estimate [E] from 1 recorded run: 22.0 s to 22.0 s (p50 22.0 s): "
      assert text =~ "10 ms to 10 ms per mutant (p50 10 ms) plus 12.0 s before the first"
      assert Size.estimate_text(nil) == "estimate [E]: no recorded run to estimate from"
    end
  end

  describe "check/3" do
    test "passes a plan within the limit, or with no limit" do
      inventory = inventory([{"lib/a.ex", 5}], 10)
      assert Size.check(inventory, 5, []) == :ok
      assert Size.check(inventory([{"lib/a.ex", 50}]), :none, []) == :ok
    end

    test "refuses a larger plan with the count, the largest files and the estimate" do
      inventory = inventory([{"lib/a.ex", 4}, {"lib/b.ex", 3}])
      history = fn -> [record(100, 1_000)] end

      assert {:error, %Error{type: :usage, message: message, details: details}} =
               Size.check(inventory, 6, history: history)

      assert message =~ "the plan has 7 mutants, more than plan_limit (6)"
      assert message =~ "largest files: lib/a.ex (4), lib/b.ex (3)"
      assert message =~ "estimate [E] from 1 recorded run"
      assert message =~ "--size-ok"
      assert details.mutants == 7 and details.plan_limit == 6
      assert [%{file: "lib/a.ex", mutants: 4} | _] = details.top_files
      assert details.estimate.runs == 1

      assert {:error, %Error{details: %{estimate: nil}}} = Size.check(inventory, 6, [])
    end

    test "--size-ok, or --max-mutants within the limit, lets a larger plan run" do
      inventory = inventory([{"lib/a.ex", 7}])
      assert Size.check(inventory, 6, size_ok: true) == :ok
      assert Size.check(inventory, 6, max_mutants: 6) == :ok
      assert {:error, _} = Size.check(inventory, 6, max_mutants: 7)
    end
  end

  describe "the estimate's sampling, exactly" do
    defp counts_record(counts, mutants_ms) do
      %{record(0, mutants_ms) | "counts" => counts}
    end

    test "every job that gave a verdict or a harness error counts, less reused ones" do
      for status <- ["killed", "survived", "timeout", "harness_error"] do
        estimate = Size.estimate([counts_record(%{status => 4, "reused" => 2}, 1_000)], 0)
        assert estimate.per_mutant_ms.p50 == 500, status
      end
    end

    test "a run of one job lasting 1 ms is a sample" do
      assert %{per_mutant_ms: %{p50: 1}} = Size.estimate([record(1, 1)], 10)
    end

    test "per-job and wall figures are rounded, not truncated" do
      # 5 ms over 2 jobs: 2.5 ms a job, 7.5 ms for 3 mutants.
      estimate = Size.estimate([record(2, 5)], 3)
      assert estimate.per_mutant_ms == %{p50: 3, min: 3, max: 3}
      assert estimate.wall_ms == %{p50: 12_008, min: 12_008, max: 12_008}
    end

    test "the p50 of an even number of runs is the lower middle" do
      estimate = Size.estimate([record(100, 1_000), record(100, 3_000)], 0)
      assert estimate.per_mutant_ms == %{p50: 10, min: 10, max: 30}
    end

    test "a record whose phases are not a list is no sample" do
      assert Size.estimate([%{record(1, 100) | "phases" => "garbled"}], 10) == nil
    end
  end

  describe "the refusal's text, exactly" do
    test "the count and limit, the largest files, the estimate, then what to do" do
      inventory = inventory([{"lib/a.ex", 4}, {"lib/b.ex", 3}])

      assert {:error, %Error{message: message}} =
               Size.check(inventory, 6, history: fn -> [record(100, 1_000)] end)

      assert message ==
               Enum.join(
                 [
                   "the plan has 7 mutants, more than plan_limit (6)",
                   "  largest files: lib/a.ex (4), lib/b.ex (3)",
                   "  estimate [E] from 1 recorded run: 12.1 s to 12.1 s (p50 12.1 s): 10 ms to " <>
                     "10 ms per mutant (p50 10 ms) plus 12.0 s before the first; more where the " <>
                     "tests reach the code through processes",
                   "Narrow the scope (--since REF, --files PATH, --core), or pass --size-ok to " <>
                     "run it anyway (plan_limit in .juggernaut.exs sets the limit)."
                 ],
                 "\n"
               )
    end

    test "a widened plan names what widened it, and its remedy is --size-ok or plan_limit" do
      inventory = inventory([{"lib/a.ex", 4}, {"lib/b.ex", 3}])

      assert {:error, %Error{message: message}} =
               Size.check(inventory, 6, widened: ["mix.exs", "mix.lock"])

      assert message ==
               Enum.join(
                 [
                   "the plan has 7 mutants, more than plan_limit (6)",
                   "  largest files: lib/a.ex (4), lib/b.ex (3)",
                   "  estimate [E]: no recorded run to estimate from",
                   "mix.exs, mix.lock changed, so the changed scope adds the core: pass " <>
                     "--size-ok to run it, or raise plan_limit in .juggernaut.exs."
                 ],
                 "\n"
               )
    end

    test "an estimate from several runs names them in the plural" do
      text =
        [record(100, 1_000), record(100, 2_000)] |> Size.estimate(1_000) |> Size.estimate_text()

      assert text ==
               "estimate [E] from 2 recorded runs: 22.0 s to 32.0 s (p50 22.0 s): 10 ms to 20 ms " <>
                 "per mutant (p50 10 ms) plus 12.0 s before the first; more where the tests reach " <>
                 "the code through processes"
    end
  end
end
