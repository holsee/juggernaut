defmodule Juggernaut.EngineTest do
  @moduledoc """
  The engine's pure steps: the previous killers read back from the recorded run, and the
  boot lane's share of `--max-mutants`. The whole pipeline runs end to end in
  `Mix.Tasks.JuggernautRunTest`.
  """
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Engine
  alias Juggernaut.Engine.Checkout
  alias Juggernaut.Error
  alias Juggernaut.Fixtures
  alias Juggernaut.Mutant
  alias Juggernaut.Result
  alias Juggernaut.Runner.Schedule
  alias Juggernaut.Store.Layout
  alias Juggernaut.Store.Runs

  @moduletag :tmp

  test "pool_options/2 gives each worker's boot the setup and the lasting settings",
       %{tmp_dir: dir} do
    File.mkdir_p!(Path.join(dir, "lib"))
    File.write!(Path.join(dir, "mix.lock"), "%{}\n")

    File.write!(
      Path.join(dir, ".juggernaut.exs"),
      "[worker_setup: [], lasting_supervisors: [:sessions], lasting_servers: [MyApp.Ring]]"
    )

    {:ok, config} = Juggernaut.Config.load(dir, %{})
    request = %{config: config, env: %{}, workers: nil, root: dir, worker_opts: []}

    assert {:ok, opts} = Engine.pool_options(request)
    assert opts[:boot] == %{setup: [], lasting: [:sessions], lasting_servers: [MyApp.Ring]}
  end

  describe "killers/1" do
    test "no recorded run has no killers", %{tmp_dir: dir} do
      assert Engine.killers(dir) == %{}
      {:ok, :created} = Layout.ensure(dir)
      assert Engine.killers(dir) == %{}
    end

    test "each killed mutant's key maps to its killing test, read back from the store", %{
      tmp_dir: dir
    } do
      {:ok, :created} = Layout.ensure(dir)
      run = Fixtures.run()
      :ok = Runs.write(dir, run)

      keys = Map.new(run.mutants, &{&1.id, &1.key})
      killer = {Demo.GrantTest, :"test case at line 12"}

      assert Engine.killers(dir) == %{
               keys["Grant.check/2:relational:4be1c09"] => killer,
               keys["Grant.check/2:boolean:91aa0e2"] => killer
             }
    end

    test "a later run that ended in exit 3 does not lose the last scored run's killers", %{
      tmp_dir: dir
    } do
      {:ok, :created} = Layout.ensure(dir)
      run = Fixtures.run()
      :ok = Runs.write(dir, run)
      killers = Engine.killers(dir)
      assert map_size(killers) == 2

      summary = %{run.summary | verdict: :error, exit_code: 3, error: "baseline failed"}
      failed = Fixtures.run(id: "20261124T000000Z-0bad", summary: summary, results: %{})
      :ok = Runs.write(dir, failed)

      assert Engine.killers(dir) == killers
    end

    test "a later complete run with a harness_error mutant is the run killers read", %{
      tmp_dir: dir
    } do
      {:ok, :created} = Layout.ensure(dir)
      run = Fixtures.run()
      :ok = Runs.write(dir, run)

      # Verdict error (exit 3) only because one mutant is a harness_error; no
      # infrastructure error ended it, and it holds all its results.
      broken = "Grant.check/2:relational:4be1c09"
      results = Map.update!(run.results, broken, &%{&1 | status: :harness_error, killed_by: nil})
      summary = %{run.summary | verdict: :error, exit_code: 3, error: nil}
      later = Fixtures.run(id: "20261124T000000Z-0bad", summary: summary, results: results)
      :ok = Runs.write(dir, later)

      keys = Map.new(later.mutants, &{&1.id, &1.key})

      assert Engine.killers(dir) == %{
               keys["Grant.check/2:boolean:91aa0e2"] => {Demo.GrantTest, :"test case at line 12"}
             }
    end

    test "the recorded killer becomes the strike of the mutant's next job", %{tmp_dir: dir} do
      {:ok, :created} = Layout.ensure(dir)
      run = Fixtures.run()
      :ok = Runs.write(dir, run)

      [%Mutant{} = mutant | _] = run.mutants
      killer = {Demo.GrantTest, :"test case at line 12"}
      other = {Demo.ClientTest, :"test case at line 88"}

      opts = [
        selections: %{},
        tests: [other, killer],
        durations: %{other => 10, killer => 5_000},
        killers: Engine.killers(dir),
        timeout: [multiplier: 2, min_ms: 1_000]
      ]

      job = Schedule.job(mutant, %{selection: :file, tests: [other, killer]}, opts)
      assert job.tests == [killer, other] and job.strike == [killer]

      unknown = %Mutant{mutant | key: "never-killed"}
      job = Schedule.job(unknown, %{selection: :file, tests: [other, killer]}, opts)
      assert job.tests == [other, killer] and job.strike == nil
    end
  end

  describe "boot_reason/1" do
    @boot "it runs while the app starts or the tests load"

    test "a boot-lane mutant with no warm-first attempt keeps the boot reason" do
      assert Engine.boot_reason(nil) == @boot
    end

    test "a warm-first kill says its tests ran first in the boot lane, and why it is no verdict" do
      warm = %Result{
        mutant_id: "m",
        status: :killed,
        kill_kind: :assertion,
        tests: [Fixtures.test_ref("a", 3)]
      }

      assert Engine.boot_reason(warm) ==
               @boot <>
                 "; on a warm worker 1 test killed it, so its tests ran first here (a warm kill " <>
                 "is no verdict: the app booted with the mutant off)"
    end

    test "a warm-first attempt that gave no strike says what it found" do
      tests = [Fixtures.test_ref("a", 3), Fixtures.test_ref("b", 4)]
      warm = %Result{mutant_id: "m", status: :survived, tests: tests}

      assert Engine.boot_reason(warm) ==
               @boot <> "; on a warm worker 2 tests ran without killing it"

      assert Engine.boot_reason(%{warm | status: :killed, kill_kind: :timeout}) ==
               @boot <> "; on a warm worker 2 tests killed it only by a timeout"

      lost = %{warm | status: :harness_error, reason: "the worker failed"}

      assert Engine.boot_reason(lost) ==
               @boot <> "; on a warm worker 2 tests gave no verdict: the worker failed"
    end
  end

  describe "boot_share/3" do
    defp boot_job(id), do: %{mutant: %Mutant{id: id, key: id}, selection: :boot}

    defp main_results(statuses) do
      statuses
      |> Enum.with_index()
      |> Map.new(fn {status, i} -> {"m#{i}", %Result{mutant_id: "m#{i}", status: status}} end)
    end

    test "with no limit every boot-lane job runs" do
      jobs = [boot_job("b1"), boot_job("b2")]
      assert Engine.boot_share(jobs, nil, main_results([:killed])) == {jobs, []}
    end

    test "the boot lane gets what is left of N after the mutants the main jobs ran" do
      jobs = [boot_job("b1"), boot_job("b2"), boot_job("b3")]

      assert {[%{mutant: %{id: "b1"}}], cut} =
               Engine.boot_share(jobs, 3, main_results([:killed, :survived, :pending]))

      assert Enum.map(cut, &{&1.mutant_id, &1.status, &1.selection}) ==
               [{"b2", :pending, :boot}, {"b3", :pending, :boot}]
    end

    test "when the main jobs used all of N, every boot-lane job is pending under N" do
      jobs = [boot_job("b1"), boot_job("b2")]

      assert {[], cut} = Engine.boot_share(jobs, 2, main_results([:killed, :survived]))
      assert Enum.map(cut, & &1.reason) == List.duplicate("not run: --max-mutants 2", 2)
    end

    test "a limit larger than every job leaves nothing pending" do
      jobs = [boot_job("b1")]
      assert Engine.boot_share(jobs, 10, main_results([:killed])) == {jobs, []}
    end
  end

  describe "named/2" do
    @mutants [
      %Mutant{id: "Demo.f/1:integer:abcd123", key: "k1"},
      %Mutant{id: "Demo.f/1:atom:abcd999", key: "k2"},
      %Mutant{id: "Demo.g/0:string:0f1e2d3", key: "k3"}
    ]

    test "gives the named mutants in the order named" do
      assert {:ok, [%{key: "k3"}, %{key: "k1"}]} =
               Engine.named(@mutants, ["0f1e2d3", "Demo.f/1:integer:abcd123"])

      assert Engine.named(@mutants, []) == {:ok, []}
    end

    test "an id that names nothing is a usage error naming it" do
      assert {:error, %Error{type: :usage} = error} = Engine.named(@mutants, ["0f1e2d3", "ffff"])
      assert error.message == ~s(unknown mutant id "ffff")
      assert error.details == %{id: "ffff"}
    end

    test "an id that names several is a usage error listing them" do
      assert {:error, %Error{type: :usage} = error} = Engine.named(@mutants, ["abcd"])

      assert error.message ==
               ~s(ambiguous mutant id "abcd": Demo.f/1:integer:abcd123, Demo.f/1:atom:abcd999)

      assert error.details == %{
               id: "abcd",
               candidates: ["Demo.f/1:integer:abcd123", "Demo.f/1:atom:abcd999"]
             }
    end
  end

  describe "defaults/1" do
    test "fills every optional key, a request's own value first" do
      :rand.seed(:exsss, {1, 2, 3})
      seed = :rand.uniform(999_999)
      :rand.seed(:exsss, {1, 2, 3})
      filled = Engine.defaults(%{root: "/p", lane: :gate})

      assert Map.delete(filled, :on_event) |> Map.delete(:inventory_filter) == %{
               root: "/p",
               lane: :gate,
               env: System.get_env(),
               argv: [],
               seed: seed,
               workers: nil,
               max_mutants: nil,
               budget_ms: nil,
               fail_fast: false,
               strict_ignores: false,
               plan_opts: [],
               deps_path: "/p/deps",
               path_deps: [],
               worker_opts: [],
               git: &Checkout.quiet/2,
               record?: true,
               reconfirm?: true,
               verify?: true,
               cache: true,
               lock?: true,
               force_unlock: false,
               size_ok: false,
               fail_on_empty: false,
               warm_safe: true,
               harness: Juggernaut.Engine.Harness
             }

      assert filled.on_event.(:anything) == :ok
      assert filled.inventory_filter.(%{mutants: []}) == {:ok, %{mutants: []}}
    end

    test "the inner lane fails fast unless told otherwise" do
      assert Engine.defaults(%{root: "/p", lane: :inner}).fail_fast == true
      assert Engine.defaults(%{root: "/p", lane: :inner, fail_fast: false}).fail_fast == false
      assert Engine.defaults(%{root: "/p", lane: :gate, seed: 3}).seed == 3
    end

    test "the seed is drawn from 1 to 999 999" do
      seeds = for _ <- 1..200, do: Engine.defaults(%{root: "/p", lane: :gate}).seed
      assert Enum.all?(seeds, &(&1 in 1..999_999))
    end
  end

  test "test_paths/1: :project is test, a list is itself" do
    assert Engine.test_paths(struct(Juggernaut.Config, test_paths: :project)) == ["test"]

    assert Engine.test_paths(struct(Juggernaut.Config, test_paths: ["spec", "t"])) == [
             "spec",
             "t"
           ]
  end

  test "named/2 stops at the first id that names nothing" do
    mutants = [%Mutant{id: "Demo.f/1:integer:abcd123", key: "k1"}]
    assert {:error, %Error{} = error} = Engine.named(mutants, ["ffff", "eeee"])
    assert error.details == %{id: "ffff"}
  end

  describe "pool_options/2" do
    @tag :tmp
    test "sizes the pool within the budget, less the reserve, at most --workers", %{
      tmp_dir: dir
    } do
      File.mkdir_p!(Path.join(dir, "lib"))
      File.write!(Path.join(dir, "mix.lock"), "%{}\n")

      File.write!(
        Path.join(dir, ".juggernaut.exs"),
        "[workers: 4, connections: [budget: 6, per_worker: 2]]"
      )

      {:ok, config} = Juggernaut.Config.load(dir, %{})
      request = %{config: config, env: %{"A" => "1"}, workers: nil, root: dir, worker_opts: []}

      assert {:ok, opts} = Engine.pool_options(request)
      assert opts[:size] == 3
      assert opts[:controller_env] == %{"A" => "1"}
      assert {:ok, opts} = Engine.pool_options(request, 1)
      assert opts[:size] == 2
      assert {:ok, opts} = Engine.pool_options(%{request | workers: 2})
      assert opts[:size] == 2
      assert {:ok, opts} = Engine.pool_options(%{request | workers: 10})
      assert opts[:size] == 3
    end
  end

  test "boot_share/3 never gives a negative share" do
    jobs = for id <- ["b1", "b2"], do: %{mutant: %Mutant{id: id, key: id}, selection: :boot}
    ran = Map.new(1..3, &{"m#{&1}", %Result{mutant_id: "m#{&1}", status: :killed}})
    assert {[], [_, _]} = Engine.boot_share(jobs, 2, ran)
  end

  # HOL-610: every cached result rests on what each worker ran as it started.
  test "boot_footprint/1 is the union over the workers, :incomplete if one could not count" do
    a = {"lib/a.ex", A, :start, 2}
    b = {"lib/b.ex", B, :init, 1}

    assert Enum.sort(
             Engine.boot_footprint([{1, %{boot_footprint: [a, b]}}, {2, %{boot_footprint: [b]}}])
           ) == [a, b]

    assert Engine.boot_footprint([
             {1, %{boot_footprint: [a]}},
             {2, %{boot_footprint: :incomplete}}
           ]) ==
             :incomplete

    assert Engine.boot_footprint([{1, %{boot_footprint: [a]}}, {2, %{boot_footprint: nil}}]) ==
             :incomplete

    assert Engine.boot_footprint([{1, %{}}]) == []
    assert Engine.boot_footprint([]) == :incomplete
  end
end
