defmodule Juggernaut.ReportTest do
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.FileGuard
  alias Juggernaut.Fixtures
  alias Juggernaut.Report
  alias Juggernaut.Store
  alias Juggernaut.Store.History
  alias Juggernaut.Store.Layout
  alias Juggernaut.Store.Runs

  @moduletag :tmp

  setup %{tmp_dir: dir} do
    for {file, text} <- Fixtures.sources() do
      path = Path.join(dir, file)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, text)
    end

    store = Store.root(dir)
    {:ok, :created} = Layout.ensure(store)

    for run <- [Fixtures.run(), Fixtures.later_run()] do
      :ok = Runs.write(store, run)
      :ok = History.append(store, run)
    end

    %{ctx: %{env: %{}, root: dir}, store: store}
  end

  defp embedded(path) do
    [_, json] =
      Regex.run(~r{id="juggernaut-data">(.*?)</script>}s, File.read!(path))

    Jason.decode!(json)
  end

  test "writes the latest run's page to the store, compared with the run before", %{
    ctx: ctx,
    store: store
  } do
    assert {:ok, path} = Report.write(ctx, [])
    assert path == Layout.report_file(store)

    doc = embedded(path)
    assert doc["run"]["id"] == "20261124T090000Z-0b0b"
    assert doc["previous"] == "20261123T150102Z-7f3a"
    assert doc["sources"]["lib/demo/grant.ex"] =~ "def check(a, b) do"
    assert Enum.map(doc["trends"], & &1["selected"]) == [false, true]
  end

  test "an earlier run, with the history up to it, to an output path", %{ctx: ctx, tmp_dir: dir} do
    assert {:ok, path} = Report.write(ctx, run: {:latest, 1}, output: "out/report.html", limit: 5)
    assert path == Path.join(dir, "out/report.html")

    doc = embedded(path)
    assert doc["run"]["id"] == "20261123T150102Z-7f3a"
    assert doc["previous"] == nil
    assert Enum.map(doc["trends"], & &1["run_id"]) == ["20261123T150102Z-7f3a"]
  end

  describe "through the file guard (HOL-166)" do
    test "an output in the working directory is the project's own file: written", %{
      ctx: ctx,
      tmp_dir: dir
    } do
      # The guarded working directory is a scratch one: the page's directory holds it.
      FileGuard.put_cwd(Path.join(dir, "out"))
      assert {:ok, path} = Report.write(ctx, output: "out/report.html")
      assert path == Path.join(dir, "out/report.html")
    end

    test "an output that is the working directory is refused, naming the report", %{
      ctx: ctx,
      tmp_dir: dir
    } do
      FileGuard.put_cwd(Path.join(dir, "out/report.html"))

      assert {:error, %Juggernaut.Error{category: "sandbox", details: details}} =
               Report.write(ctx, output: "out/report.html")

      assert details.caller == "the report"
    end
  end

  test "an unknown run is a usage error", %{ctx: ctx} do
    assert {:error, %Juggernaut.Error{type: :usage}} =
             Report.write(ctx, run: {:id, "20200101T000000Z-0000"})
  end

  test "a page that cannot be written is an infrastructure error", %{ctx: ctx, tmp_dir: dir} do
    File.write!(Path.join(dir, "blocker"), "")

    assert {:error, %Juggernaut.Error{type: :infrastructure, message: message} = error} =
             Report.write(ctx, output: "blocker/index.html")

    assert %{path: path} = error.details
    assert map_size(error.details) == 1
    assert String.ends_with?(path, "blocker/index.html")
    assert message =~ ~r/\Acannot write #{Regex.escape(path)}: [a-z ]+\z/
    assert {error.category, error.retry} == {"filesystem", false}
  end

  test "previous/2 is nil for the oldest or an unreadable run", %{store: store} do
    assert Report.previous(store, "20261123T150102Z-7f3a") == nil
    assert Report.previous(store, "20990101T000000Z-0000") == nil

    assert %Juggernaut.Run{id: "20261123T150102Z-7f3a"} =
             Report.previous(store, "20261124T090000Z-0b0b")

    File.rm!(Layout.mutants_file(store, "20261123T150102Z-7f3a"))
    assert Report.previous(store, "20261124T090000Z-0b0b") == nil
  end

  test "select/3 ends with the run when the history holds it, else with the newest" do
    records = Enum.map(1..5, &%{"run_id" => "r#{&1}"})

    assert Report.select(records, "r3", 2) == [%{"run_id" => "r2"}, %{"run_id" => "r3"}]
    assert Report.select(records, "r9", 2) == [%{"run_id" => "r4"}, %{"run_id" => "r5"}]
    assert Report.select(records, "r1", 10) == [%{"run_id" => "r1"}]
  end
end
