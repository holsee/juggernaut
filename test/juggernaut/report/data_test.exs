defmodule Juggernaut.Report.DataTest do
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Fixtures
  alias Juggernaut.Report.Data
  alias Juggernaut.Store.History

  defp inputs(overrides \\ %{}) do
    Map.merge(
      %{
        run: Fixtures.run(),
        previous: nil,
        history:
          Enum.map([Fixtures.run(), Fixtures.later_run()], &History.record/1) |> stringify(),
        options: Juggernaut.View.options!(sources: Fixtures.sources())
      },
      overrides
    )
  end

  defp stringify(records), do: records |> Jason.encode!() |> Jason.decode!()

  # HOL-608 review: like the agent documents, the page's data has the key only then.
  test "unfinished_run is there only after a run that left no result" do
    refute Map.has_key?(Data.build(inputs()), :unfinished_run)

    unfinished = %{
      run_id: "20261125T090000Z-dead",
      started_at: "2026-11-25T09:00:00Z",
      state: :stopped
    }

    options = Juggernaut.View.options!(sources: Fixtures.sources(), unfinished_run: unfinished)
    assert %{unfinished_run: %{message: _}} = Data.build(inputs(%{options: options}))
  end

  test "the document names the run and holds every section" do
    data = Data.build(inputs())

    assert %{format: 1, kind: "report", previous: nil} = data
    assert data.juggernaut == Juggernaut.version()

    assert %{
             id: "20261123T150102Z-7f3a",
             lane: :gate,
             scope: "changed vs main (2 files)",
             commit: "84d4297",
             dirty: true,
             actor: "agent:builder-3",
             workers: 4,
             started_at: "2026-11-23T15:01:02.000Z"
           } = data.run

    assert length(data.mutants) == 6
    assert Map.keys(data.sources) == ["lib/demo/client.ex", "lib/demo/grant.ex"]
    assert [%{file: "lib/demo/grant.ex"}, %{file: "lib/demo/client.ex"}] = data.files
    assert data.tests.jobs == 2
    # The inspector reads each selection in the CLI's words (B8b).
    assert data.selections.file == Juggernaut.View.selection_text(:file)
    assert Enum.sort(Map.keys(data.selections)) == Enum.sort(Juggernaut.Result.selections())
    assert [%{selected: true, run_id: "20261123T150102Z-7f3a"}, %{selected: false}] = data.trends
  end

  test "the run section holds every field of the run, and no finish time while it runs" do
    run = Fixtures.run()

    assert Data.build(inputs(%{run: run})).run == %{
             id: "20261123T150102Z-7f3a",
             started_at: "2026-11-23T15:01:02.000Z",
             finished_at: "2026-11-23T15:01:43.230Z",
             actor: "agent:builder-3",
             lane: :gate,
             scope: "changed vs main (2 files)",
             commit: "84d4297",
             dirty: true,
             workers: 4,
             seed: 1234,
             version: run.version,
             elixir: run.elixir,
             otp: run.otp,
             argv: ["--format", "agent"]
           }

    assert Data.build(inputs(%{run: %{run | finished_at: nil}})).run.finished_at == nil
  end

  test "a mutant carries what the inspector shows" do
    data = Data.build(inputs())
    [killed, _timeout, survived, no_cov, ignored, pending] = data.mutants
    test_ref = fn [index | _] -> Enum.at(data.test_refs, index) end

    assert %{
             id: "Grant.check/2:relational:4be1c09",
             hash: "4be1c09",
             file: "lib/demo/grant.ex",
             line: 41,
             column: 5,
             end_line: 41,
             end_column: 10,
             function: "Demo.Grant.check/2",
             family: "relational:>=",
             core: true,
             status: :killed,
             shown: :killed,
             survivor: false,
             new: nil,
             kill_kind: :assertion,
             test_lane: :integration,
             killed_by: [_, 14, :failed],
             tests: [[_, 14, :failed]],
             control: :passed,
             verify: "mix juggernaut.check 4be1c09"
           } = killed

    assert %{id: "test/demo/grant_test.exs:12", name: "test case at line 12", line: 12} =
             test_ref.(killed.killed_by)

    assert test_ref.(hd(killed.tests)) == test_ref.(killed.killed_by)

    assert %{shown: :survived, survivor: true, nearest_miss: %{site_hits: 3}, killed_by: nil} =
             survived

    assert %{shown: :no_coverage, selection: :none, tests: []} = no_cov
    assert %{status: :ignored, ignore: %{prefix: "mutare:ignore", reason: "log text"}} = ignored
    assert %{status: :pending, shown: :pending} = pending
    assert Enum.map(data.mutants, & &1.origin) == List.duplicate(nil, 6)
  end

  # Review-0.6.0-d R2-1: the inspector says why an unproven mutant was not decided.
  test "an unproven mutant carries its origin" do
    data = Data.build(inputs(%{run: Fixtures.unproven_run()}))
    unproven = Enum.filter(data.mutants, &(&1.status == :unproven))
    assert [_, _, _] = unproven
    assert Enum.all?(unproven, &(&1.origin == :build))
  end

  test "each test is written once, however many mutants ran it" do
    # notbot's 2067-mutant run made a 39.5 MB page: 382 suite jobs each listed every test
    # in full. A mutant now points into one table of tests.
    run = Fixtures.run()
    [first | _] = run.mutants
    suite = for n <- 1..300, do: Fixtures.test_ref("suite", n, outcome: :passed)

    mutants =
      for n <- 1..200 do
        hash = n |> Integer.to_string() |> String.pad_leading(7, "0")
        %{first | id: "Grant.check/2:relational:" <> hash, key: "suite-#{n}"}
      end

    results =
      Map.new(mutants, fn m ->
        {m.id,
         %Juggernaut.Result{
           mutant_id: m.id,
           status: :survived,
           selection: :suite,
           tests: suite,
           duration_ms: 900
         }}
      end)

    data = Data.build(inputs(%{run: %{run | mutants: mutants, results: results}}))

    assert length(data.test_refs) == 300
    assert Enum.map(data.test_refs, & &1.id) == Enum.sort(Enum.map(suite, & &1.id))
    assert data.test_refs |> Enum.map(& &1.id) |> Enum.uniq() |> length() == 300

    [m | _] = data.mutants
    assert length(m.tests) == 300
    assert Enum.all?(m.tests, &match?([index, 14, :passed] when is_integer(index), &1))

    # 60 000 references, each a few bytes: written in full, each one repeated an id, a
    # name and a file of over 100 bytes here.
    bytes = byte_size(Jason.encode!(data))
    assert bytes < 60_000 * 30
  end

  test "tests a loop defines on one line keep their own names" do
    # A test id is only file:line, so `for name <- ..., do: test "refuses #{name}"` gives
    # every test one id. Keyed by id alone, the inspector named the last one for all.
    data = Data.build(inputs(%{run: Fixtures.loop_run()}))
    [killed | _] = data.mutants
    name = fn [index | _] -> Enum.at(data.test_refs, index).name end

    loop = Enum.filter(data.test_refs, &(&1.id == "test/demo/loop_test.exs:10"))
    assert Enum.map(loop, & &1.name) == ["test refuses a", "test refuses b"]
    assert Enum.map(killed.tests, name) == ["test refuses a", "test refuses b"]
    assert [[_, 14, :passed], [_, 14, :failed]] = killed.tests
    assert name.(killed.killed_by) == "test refuses b"
  end

  test "survivors are marked new against the previous run" do
    data = Data.build(inputs(%{run: Fixtures.later_run(), previous: Fixtures.run()}))

    assert data.previous == "20261123T150102Z-7f3a"
    by_hash = Map.new(data.mutants, &{&1.hash, &1.new})
    assert by_hash["4be1c09"] == true
    assert by_hash["5c2d7e1"] == false
    assert by_hash["0a91c3e"] == nil
  end

  test "a timeout scored as survived is shown as a timeout" do
    data = Data.build(inputs(%{options: Juggernaut.View.options!(timeouts: :survived)}))
    assert %{status: :killed, shown: :timeout, survivor: true} = Enum.at(data.mutants, 1)
  end

  test "a source that cannot be read is nil" do
    data = Data.build(inputs(%{options: Juggernaut.View.options!([])}))
    assert data.sources == %{"lib/demo/client.ex" => nil, "lib/demo/grant.ex" => nil}
  end

  test "performance holds the measured profile, reuse as recorded and phase history" do
    perf = Data.build(inputs()).performance

    assert perf.wall_ms == 41_230
    assert hd(perf.phases) == %{name: "config", ms: 12}
    assert perf.jobs == 2

    assert perf.reused == %{
             results: 1,
             recorded_ms: 3020,
             miss: %{globals: nil, mutants: %{new: 3, code: 1}, unkeyed: []},
             basis: "recorded durations of the reused results"
           }

    assert [%{selection: :tests, jobs: 2, p50: 18, max: 31}] = perf.selection
    assert perf.statuses[:killed] == 2

    assert [%{reason: "boot lane", count: 1}, %{reason: "registered names drifted"}] =
             perf.recycles

    assert perf.phase_history.names == ~w(config plan sync compile pool_boot probe mutants report)
    assert length(perf.phase_history.runs) == 2
  end

  test "job?/1" do
    assert Data.job?(%Juggernaut.Result{mutant_id: "a", status: :killed, selection: :tests})

    refute Data.job?(%Juggernaut.Result{
             mutant_id: "a",
             status: :killed,
             selection: :tests,
             reused_from: "r"
           })

    refute Data.job?(%Juggernaut.Result{mutant_id: "a", status: :no_coverage, selection: :none})
  end
end
