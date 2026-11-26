defmodule Juggernaut.Report.CodeMapTest do
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Fixtures
  alias Juggernaut.Report.CodeMap
  alias Juggernaut.View

  test "files core first, each with its functions counted by outcome" do
    [grant, client] = CodeMap.build(Fixtures.run(), View.options!([]))

    assert %{
             file: "lib/demo/grant.ex",
             core: true,
             score: 100.0,
             total: 2,
             killed: 2,
             survivors: 0,
             unscored: 0,
             density: +0.0
           } = grant

    assert [
             %{
               function: "Demo.Grant.check/2",
               line: 41,
               core: true,
               mutants: ["4be1c09", "91aa0e2"]
             }
           ] =
             grant.functions

    assert %{file: "lib/demo/client.ex", core: false, score: +0.0, total: 4, survivors: 2} =
             client

    assert Enum.map(
             client.functions,
             &{&1.function, &1.line, &1.killed, &1.survivors, &1.unscored, &1.density}
           ) ==
             [
               {"Demo.Client.backoff/1", 106, 0, 1, 0, 1.0},
               {"Demo.Client.retry/2", 120, 0, 1, 1, 1.0},
               {"Demo.Client.log/1", 130, 0, 0, 1, nil}
             ]
  end

  test "a timeout scored as survived counts as a survivor" do
    [grant | _] = CodeMap.build(Fixtures.run(), View.options!(timeouts: :survived))
    assert %{killed: 1, survivors: 1, density: 0.5} = grant
  end

  test "non-core files are ordered by density, highest first" do
    run = Fixtures.run()
    run = %{run | mutants: Enum.map(run.mutants, &%{&1 | core?: false})}

    assert Enum.map(CodeMap.build(run, View.options!([])), & &1.file) == [
             "lib/demo/client.ex",
             "lib/demo/grant.ex"
           ]
  end

  test "without a summary a file has no recorded score" do
    files = CodeMap.build(%{Fixtures.run() | summary: nil}, View.options!([]))
    assert Enum.all?(files, &is_nil(&1.score))
  end

  test "outcome/3 classifies results" do
    run = Fixtures.run()
    opts = View.options!([])

    assert Enum.map(run.mutants, &CodeMap.outcome(run, &1, opts)) ==
             [:killed, :killed, :survivor, :survivor, :unscored, :unscored]
  end
end
