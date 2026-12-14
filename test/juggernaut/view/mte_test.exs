defmodule Juggernaut.View.MTETest do
  use Juggernaut.UnitCase, async: true

  import Juggernaut.Golden

  alias Juggernaut.Fixtures
  alias Juggernaut.Result
  alias Juggernaut.SchemaCheck
  alias Juggernaut.View.MTE

  @schema "test/fixtures/mte/schema.json" |> File.read!() |> Jason.decode!()
  @opts [sources: Fixtures.sources(), thresholds: [changed: 75]]
  @loop_id "test/demo/loop_test.exs:10"

  defp run(opts \\ []), do: Fixtures.run(Keyword.merge([version: "0.0.0-test"], opts))

  defp field(%Jason.OrderedObject{values: values}, key),
    do: values |> List.keyfind!(key, 0) |> elem(1)

  defp report(run, opts \\ @opts),
    do: run |> MTE.render(opts) |> IO.iodata_to_binary() |> Jason.decode!()

  defp mutants(report) do
    report["files"] |> Map.values() |> Enum.flat_map(& &1["mutants"]) |> Map.new(&{&1["id"], &1})
  end

  test "matches the golden report" do
    output = run() |> MTE.render(@opts) |> IO.iodata_to_binary()
    assert_golden("mutation.json", Jason.Formatter.pretty_print(output) <> "\n")
  end

  test "passes the schema checks" do
    assert SchemaCheck.errors(@schema, report(run())) == []
    assert SchemaCheck.errors(@schema, report(run(), [])) == []
  end

  # HOL-195: a finished run's exit 3 carries its kind, as the agent document does.
  test "the run's verdict, exit code and harness error, at the top and per mutant" do
    report = report(Fixtures.harness_run(2, version: "0.0.0-test"))

    assert report["juggernaut"] == %{
             "run_id" => "20261123T150102Z-7f3a",
             "verdict" => "error",
             "exit_code" => 3,
             "error" => %{
               "category" => "control",
               "retry" => false,
               "message" => "2 mutants hit a harness error"
             },
             "unmatched_core" => [],
             "unscored_core" => [],
             "widened" => nil,
             "followed_by_name" => [],
             "invalid_mutants" => [],
             "new_ignores" => [
               %{
                 "file" => "lib/demo/client.ex",
                 "line" => 130,
                 "prefix" => "mutare:ignore",
                 "filter" => ["string"],
                 "reason" => "log text"
               }
             ],
             "new_ignores_since" => %{"commit" => "1a2b3c4", "basis" => "base", "run_id" => nil}
           }

    assert %{"status" => "RuntimeError", "juggernaut" => %{"category" => "control"} = ext} =
             mutants(report)["Client.retry/2:integer:77ab012"]

    assert ext["retry"] == false
    assert SchemaCheck.errors(@schema, report) == []

    assert %{"verdict" => "incomplete", "exit_code" => 1, "error" => nil} =
             report(run())["juggernaut"]

    refute Map.has_key?(
             mutants(report(run()))["Client.retry/2:integer:77ab012"]["juggernaut"],
             "category"
           )
  end

  # L4 of the 0.5.2 review (HOL-176): a document kept with --output names the core
  # patterns that matched nothing, as the agent document does.
  test "the top-level object lists the core patterns that name nothing" do
    scope = %{kind: :files, ref: nil, files: [], unmatched_core: ["lib/biling/**", "Demo.Nope"]}
    report = report(run(scope: scope))
    assert report["juggernaut"]["unmatched_core"] == ["lib/biling/**", "Demo.Nope"]
    assert SchemaCheck.errors(@schema, report) == []
  end

  test "the top-level object lists the core files that scored no mutant" do
    scope = %{kind: :files, ref: nil, files: [], unscored_core: ["lib/s.ex"]}
    report = report(run(scope: scope))
    assert report["juggernaut"]["unscored_core"] == ["lib/s.ex"]
    assert SchemaCheck.errors(@schema, report) == []
  end

  test "the top-level object says what widened the changed scope" do
    scope = %{kind: :changed, ref: "main", files: [], widened: %{by: ["mix.exs"], core: false}}
    report = report(run(scope: scope))
    assert report["juggernaut"]["widened"] == %{"by" => ["mix.exs"], "core" => false}
    assert SchemaCheck.errors(@schema, report) == []
    assert Map.fetch!(report(run())["juggernaut"], "widened") == nil
  end

  # HOL-299: as the agent document does, it lists the changed tests followed by name.
  test "the top-level object lists the changed tests followed by name" do
    followed = [%{test: "test/a_test.exs", sources: ["lib/a.ex"]}]
    scope = %{kind: :changed, ref: "main", files: [], followed_by_name: followed}
    report = report(run(scope: scope))

    assert report["juggernaut"]["followed_by_name"] == [
             %{"test" => "test/a_test.exs", "sources" => ["lib/a.ex"]}
           ]

    assert report(run())["juggernaut"]["followed_by_name"] == []
    assert SchemaCheck.errors(@schema, report) == []
  end

  # HOL-320: as the agent document does, it names an index the run moved aside.
  test "the top-level object names a coverage index moved aside, only then" do
    old = "/p/_build/juggernaut-old-20261207T080000Z/coverage/index.etf"
    scope = %{kind: :changed, ref: "main", files: [], index_moved_aside: old}
    report = report(run(scope: scope))
    assert report["juggernaut"]["index_moved_aside"] == old
    assert SchemaCheck.errors(@schema, report) == []
    refute Map.has_key?(report(run())["juggernaut"], "index_moved_aside")
  end

  test "a harness error's category and retry follow the mutant's other fields" do
    ext =
      Fixtures.harness_run(1, version: "0.0.0-test")
      |> MTE.render(@opts)
      |> IO.iodata_to_binary()
      |> Jason.decode!(objects: :ordered_objects)
      |> get_in(["files", "lib/demo/client.ex", "mutants"])
      |> Enum.find(&(&1["id"] == "Client.retry/2:integer:77ab012"))
      |> field("juggernaut")

    assert Enum.map(ext.values, &elem(&1, 0)) ==
             ~w(key kill_kind test_lane selection reused_from worker origin category retry)
  end

  test "the schema check catches what it should" do
    bad = report(run()) |> Map.delete("thresholds") |> put_in(["schemaVersion"], "3")
    errors = SchemaCheck.errors(@schema, bad)
    assert "$: missing required thresholds" in errors
    assert Enum.any?(errors, &(&1 =~ "$.schemaVersion"))
  end

  test "maps each status and kill kind as DESIGN.md says" do
    mutants = mutants(report(run()))

    assert %{
             "status" => "Killed",
             "killedBy" => ["test/demo/grant_test.exs:12"],
             "testsCompleted" => 1
           } =
             mutants["Grant.check/2:relational:4be1c09"]

    assert %{"status" => "Timeout", "juggernaut" => %{"reused_from" => "20261122T090000Z-0001"}} =
             mutants["Grant.check/2:boolean:91aa0e2"]

    assert %{"status" => "Survived", "coveredBy" => ["test/demo/client_test.exs:88"]} =
             mutants["Client.backoff/1:integer:0a91c3e"]

    assert %{"status" => "NoCoverage"} =
             no_coverage = mutants["Client.retry/2:return_value:5c2d7e1"]

    refute Map.has_key?(no_coverage, "coveredBy")

    assert %{"status" => "Ignored", "statusReason" => "log text"} =
             mutants["Client.log/1:string:e3f40b2"]

    assert %{"status" => "Pending"} = pending = mutants["Client.retry/2:integer:77ab012"]
    refute Map.has_key?(pending, "duration")
  end

  test "crash, boot, compile, unproven, harness, equivalent and kill results" do
    statuses = [
      {%{status: :killed, kill_kind: :crash}, "Killed",
       "the worker crashed with the mutant active"},
      {%{status: :killed, kill_kind: :boot}, "Killed",
       "the application did not start with the mutant active"},
      {%{status: :compile_error, reason: "undefined function"}, "CompileError",
       "undefined function"},
      {%{status: :harness_error, reason: "worker died"}, "RuntimeError", "worker died"},
      {%{status: :unproven, reason: "poison isolation stopped"}, "Pending",
       "poison isolation stopped"},
      {%{status: :equivalent}, "Ignored", "equivalent"},
      # A kill keeps its reason out of statusReason, which reads as a doubt on a kill.
      {%{status: :killed, kill_kind: :assertion, reason: "selection miss"}, "Killed", nil}
    ]

    for {fields, status, reason} <- statuses do
      run = run()
      [mutant | _] = run.mutants
      result = struct!(%Result{mutant_id: mutant.id, status: :pending}, fields)
      run = %{run | mutants: [mutant], results: %{mutant.id => result}}
      [reported] = report(run) |> mutants() |> Map.values()

      assert {reported["status"], reported["statusReason"]} == {status, reason}
      assert Map.fetch!(reported["juggernaut"], "origin") == nil
      assert reported["static"] == (fields[:kill_kind] == :boot || nil)
      assert SchemaCheck.errors(@schema, report(run)) == []
    end
  end

  # Review-0.6.0-d R2-1: every format names why an unproven mutant was not decided.
  test "an unproven mutant names its origin in its juggernaut object" do
    report = report(Fixtures.unproven_run(version: "0.0.0-test"))

    origins =
      for {_id, %{"status" => "Pending", "juggernaut" => ext}} <- mutants(report),
          do: ext["origin"]

    assert origins == ["build", "build", "build"]
    assert SchemaCheck.errors(@schema, report) == []
  end

  test "an ignored mutant without a result reason takes the ignore comment's reason" do
    run = run()
    mutant = Enum.find(run.mutants, &(&1.id == "Client.log/1:string:e3f40b2"))

    run = %{
      run
      | mutants: [mutant],
        results: %{mutant.id => %Result{mutant_id: mutant.id, status: :ignored}}
    }

    assert [%{"statusReason" => "log text"}] = report(run) |> mutants() |> Map.values()
  end

  test "a mutant without a result is pending; a family without a variant" do
    run = run()
    [mutant | _] = run.mutants
    run = %{run | mutants: [%{mutant | variant: nil}], results: %{}}
    [reported] = report(run) |> mutants() |> Map.values()
    assert reported["status"] == "Pending"
    assert reported["description"] == "relational"
    assert reported["juggernaut"]["key"] == mutant.key
  end

  test "top level: thresholds, sources, test files, performance, framework and config" do
    report = report(run())
    assert report["schemaVersion"] == "2"
    assert report["thresholds"] == %{"high" => 75, "low" => 75}

    assert report["files"]["lib/demo/grant.ex"]["source"] ==
             Fixtures.sources()["lib/demo/grant.ex"]

    assert report["files"]["lib/demo/grant.ex"]["language"] == "elixir"

    assert report["testFiles"]["test/demo/grant_test.exs"]["tests"] == [
             %{
               "id" => "test/demo/grant_test.exs:12",
               "name" => "test case at line 12",
               "location" => %{"start" => %{"line" => 12, "column" => 1}}
             }
           ]

    assert report["performance"] == %{
             "setup" => 12 + 210 + 3120 + 2600,
             "initialRun" => 9800,
             "mutation" => 24_900
           }

    assert report["framework"] == %{"name" => "Juggernaut", "version" => "0.0.0-test"}
    assert report["system"] == %{"ci" => false}
    assert report["config"]["run_id"] == "20261123T150102Z-7f3a"
    assert report(run(), ci: true)["system"] == %{"ci" => true}
    assert report(run(), [])["files"]["lib/demo/grant.ex"]["source"] == ""
  end

  test "tests a loop defines on one line are each listed under their shared id" do
    report = report(Fixtures.loop_run())

    assert [
             %{"id" => "test/demo/loop_test.exs:10", "name" => "test refuses a"},
             %{"id" => "test/demo/loop_test.exs:10", "name" => "test refuses b"}
           ] = report["testFiles"]["test/demo/loop_test.exs"]["tests"]

    loop =
      report |> mutants() |> Map.values() |> Enum.find(&(&1["killedBy"] == [@loop_id]))

    assert loop["coveredBy"] == [@loop_id]
    assert SchemaCheck.errors(@schema, report) == []
  end
end
