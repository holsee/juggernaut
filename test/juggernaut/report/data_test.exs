defmodule Juggernaut.Report.DataTest do
  use ExUnit.Case, async: true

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

  test "a mutant carries what the inspector shows" do
    [killed, _timeout, survived, no_cov, ignored, pending] = Data.build(inputs()).mutants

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
             killed_by: %{
               id: "test/demo/grant_test.exs:12",
               outcome: :failed,
               name: "test case at line 12"
             },
             control: :passed,
             verify: "mix juggernaut.check 4be1c09"
           } = killed

    assert %{shown: :survived, survivor: true, nearest_miss: %{site_hits: 3}, killed_by: nil} =
             survived

    assert %{shown: :no_coverage, selection: :none, tests: []} = no_cov
    assert %{status: :ignored, ignore: %{prefix: "mutare:ignore", reason: "log text"}} = ignored
    assert %{status: :pending, shown: :pending} = pending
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
