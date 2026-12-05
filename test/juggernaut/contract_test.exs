defmodule Juggernaut.ContractTest do
  @moduledoc """
  The contract of the documents agents read (HOL-205): every document Juggernaut writes
  for an agent is checked against the schema kept in the agent output guide, the guide's
  examples are checked against it too, the schema's enumerations follow the code's, and
  golden files pin the documents of each exit. A field change fails here, so it is made
  on purpose, with the guide.
  """
  use Juggernaut.UnitCase, async: true

  import Juggernaut.Golden

  alias Juggernaut.CLI
  alias Juggernaut.CLI.ExitCode
  alias Juggernaut.Contract
  alias Juggernaut.Error
  alias Juggernaut.Fixtures
  alias Juggernaut.Mutant
  alias Juggernaut.Operators.Catalog
  alias Juggernaut.Peer.Boot
  alias Juggernaut.Phase
  alias Juggernaut.Result
  alias Juggernaut.Run
  alias Juggernaut.SchemaCheck
  alias Juggernaut.Store.Layout
  alias Juggernaut.Store.Runs
  alias Juggernaut.Summary
  alias Juggernaut.TestRef
  alias Juggernaut.View.Agent
  alias Juggernaut.View.MTE
  alias Juggernaut.View.Stream, as: EventStream
  alias Mix.Tasks.Juggernaut.Check

  @opts [sources: Fixtures.sources(), test_files: Fixtures.test_files()]

  # Every kind of run the fixtures build: one of each exit and of each list a run holds.
  defp runs do
    [
      incomplete: Fixtures.run(version: "0.0.0-test"),
      harness_error: Fixtures.harness_run(1, version: "0.0.0-test"),
      harness_errors: Fixtures.harness_run(3, version: "0.0.0-test"),
      unproven: Fixtures.unproven_run(version: "0.0.0-test"),
      harness_and_unproven: Fixtures.harness_and_unproven_run(version: "0.0.0-test"),
      later: Fixtures.later_run(),
      loop: Fixtures.loop_run()
    ]
  end

  # One error of each category, as `Juggernaut.Error` builds them.
  defp errors(schema) do
    for category <- Contract.enum(schema, "error_category") do
      case category do
        "usage" ->
          Error.usage("no such flag --nope", %{flag: "--nope"})

        "config" ->
          Error.config("core must be a list", %{file: ".juggernaut.exs"})

        other ->
          Error.infrastructure("the #{other} failed", %{category: other, retry: retry?(other)})
      end
    end
  end

  # Whether a retry can help, as the guide's table of categories says (`true` for the
  # categories that can be either).
  defp retry?(category), do: category in ~w(lock probe baseline pool database server)

  setup_all do
    %{schema: Contract.schema()}
  end

  describe "the guide" do
    test "has one schema, written only in the keywords the check knows", %{schema: schema} do
      assert unknown_keywords(schema) == []
      assert unresolved_refs(schema, schema) == []
    end

    test "names a definition for each document it lists", %{schema: schema} do
      names = Map.keys(schema["definitions"])

      for name <- ~w(run error check event mutants_line mte_run mte_mutant),
          do: assert(name in names, "no definition #{name}")

      for event <- Contract.enum(schema, "event_name"),
          do: assert("event.#{event}" in names, "no definition event.#{event}")
    end

    test "its examples match the schema", %{schema: schema} do
      examples = for {name, doc} <- Contract.blocks(), name != "schema", do: {name, doc}
      assert Enum.map(examples, &elem(&1, 0)) == ~w(run error)
      for {name, doc} <- examples, do: Contract.assert_valid(schema, name, doc)
    end

    test "a renamed, removed, added or retyped field fails the check", %{schema: schema} do
      doc = decode(Agent.render(Fixtures.harness_run(1), @opts))
      assert SchemaCheck.errors(schema, "run", doc) == []

      {error, summary} = Map.pop(doc["summary"], "error")

      for {broken, message} <- [
            {Map.put(summary, "err", error), "$.summary: missing required error"},
            {summary, "$.summary: missing required error"},
            {Map.put(doc["summary"], "extra", 1), "$.summary: unexpected key extra"},
            {Map.put(doc["summary"], "exit_code", "3"), "$.summary.exit_code: \"3\" not in"},
            {put_in(doc["summary"], ["error", "category"], "oops"),
             "$.summary.error.category: \"oops\" not in"}
          ] do
        errors = SchemaCheck.errors(schema, "run", %{doc | "summary" => broken})
        assert Enum.any?(errors, &String.starts_with?(&1, message)), inspect(errors)
      end
    end

    test "its exit-code table lists 0 to 3, its error categories the schema's", %{schema: schema} do
      guide = File.read!(Contract.guide())

      assert Regex.scan(~r/^\| (\d) \| /m, guide, capture: :all_but_first) == [
               ~w(0),
               ~w(1),
               ~w(2),
               ~w(3)
             ]

      [table] =
        Regex.run(~r/\| `category` \| `retry` \| Cause \|\n(.*?)\n\n/s, guide,
          capture: :all_but_first
        )

      listed =
        ~r/^\| `(\w+)`(?:, `(\w+)`)? \|/m
        |> Regex.scan(table, capture: :all_but_first)
        |> List.flatten()
        |> Enum.reject(&(&1 == ""))

      assert Enum.sort(listed) == Enum.sort(Contract.enum(schema, "error_category"))
    end
  end

  describe "the schema's enumerations follow the code" do
    test "statuses, kill kinds, selections, controls and test lanes", %{schema: schema} do
      assert Contract.enum(schema, "status") == strings(Result.statuses())
      assert Contract.enum(schema, "kill_kind") == strings(Result.kill_kinds()) ++ [nil]
      assert Contract.enum(schema, "selection") == strings(Result.selections())
      assert Contract.enum(schema, "control") == strings(Result.controls()) ++ [nil]
      assert Contract.enum(schema, "test_lane") == strings(Result.test_lanes()) ++ [nil]

      outcomes = schema["definitions"]["stored_test"]["properties"]["outcome"]["enum"]
      assert outcomes == strings(TestRef.outcomes()) ++ [nil]
    end

    test "verdicts, rules, counts and kill kinds of the summary", %{schema: schema} do
      assert Contract.enum(schema, "verdict") == strings(Summary.verdicts())
      assert Contract.enum(schema, "rule") == strings(Summary.rules())
      summary = schema["definitions"]["summary"]["properties"]
      assert summary["counts"]["required"] == strings(Summary.count_keys())
      assert summary["kill_kinds"]["required"] == strings(Result.kill_kinds())

      misses = summary["reused"]["properties"]["miss"]["properties"]["mutants"]["properties"]
      assert Enum.sort(Map.keys(misses)) == Enum.sort(strings(Juggernaut.Cache.misses()))
    end

    test "lanes, scopes, phases, positions, categories and boot stages", %{schema: schema} do
      assert Contract.enum(schema, "lane") == strings(Run.lanes())
      assert Contract.enum(schema, "scope_kind") == strings(Run.scope_kinds())
      assert Contract.enum(schema, "phase") == strings(Phase.names())

      clocks = schema["definitions"]["phase_clocks"]["properties"]
      assert Enum.sort(Map.keys(clocks)) == Enum.sort(strings(Phase.names()))

      mutant = schema["definitions"]["stored_mutant"]["properties"]
      assert mutant["position"]["enum"] == strings(Mutant.positions())
      assert mutant["category"]["enum"] == strings(Catalog.categories()) ++ [nil]

      boot = schema["definitions"]["stored_result"]["properties"]["boots"]["items"]
      assert Enum.sort(Map.keys(boot["properties"])) == Enum.sort(strings(Boot.stage_names()))
    end

    test "a mutant's harness error has one of the schema's categories", %{schema: schema} do
      reasons = [
        nil,
        "FATAL 53300 (too_many_connections)",
        "the sandbox lost 1 files the workers boot from by the end of x's job",
        "no worker left to run the job",
        "the control's worker died by SIGKILL",
        "test fails without the mutant: test/x_test.exs:1",
        "something else"
      ]

      categories = reasons |> Enum.map(&elem(Error.reason_category(&1), 0)) |> Enum.uniq()
      assert Enum.sort(categories) == Enum.sort(Contract.enum(schema, "harness_category"))
    end

    @tag :source_corpus
    test "every error category the code names is in the schema", %{schema: schema} do
      named =
        for path <- Path.wildcard("lib/**/*.ex"),
            [category] <-
              Regex.scan(~r/category: "(\w+)"/, File.read!(path), capture: :all_but_first),
            uniq: true,
            do: category

      assert named != []
      assert named -- Contract.enum(schema, "error_category") == []
    end
  end

  describe "the run document" do
    test "of every kind of run matches the schema", %{schema: schema} do
      for {_kind, run} <- runs() do
        Contract.assert_valid(schema, "run", Agent.render(run, @opts))
      end
    end

    test "of a run ending in harness errors says what kind of exit 3 it was (HOL-195)" do
      for n <- [1, 3] do
        summary = decode(Agent.render(Fixtures.harness_run(n), @opts))["summary"]
        assert summary["exit_code"] == 3 and summary["verdict"] == "error"

        assert %{"category" => "control", "retry" => false, "message" => message} =
                 summary["error"]

        assert message =~ "#{n} mutant"
      end
    end

    test "has an exit code each verdict allows" do
      allowed = %{"pass" => [0], "fail" => [1], "incomplete" => [1], "error" => [3]}

      for {_kind, run} <- runs() do
        summary = decode(Agent.render(run, @opts))["summary"]
        assert summary["exit_code"] in allowed[summary["verdict"]]
        assert ExitCode.combine([summary["exit_code"]]) == summary["exit_code"]
      end
    end

    test "of the exit-3 and unproven runs matches its golden file" do
      for {name, run} <- [
            {"agent.harness.json", Fixtures.harness_run(2, version: "0.0.0-test")},
            {"agent.unproven.json", Fixtures.unproven_run(version: "0.0.0-test")}
          ] do
        output = Agent.render(run, @opts) |> IO.iodata_to_binary()
        assert_golden(name, Jason.Formatter.pretty_print(output) <> "\n")
      end
    end
  end

  describe "the event stream" do
    test "has a line of its own definition for each event", %{schema: schema} do
      for {_kind, run} <- runs(), line <- stream(run) do
        Contract.assert_valid(schema, "event", line)
        Contract.assert_valid(schema, "event." <> line["event"], line)
      end
    end

    test "has every event the schema names", %{schema: schema} do
      seen =
        for {_kind, run} <- runs(), line <- stream(run), uniq: true, do: line["event"]

      # A boot lane and a reuse are not in every fixture run: their definitions are
      # checked on a line of their own.
      boot_lane = {:boot_lane, %{mutants: 2, concurrency: 1, reason: "boot set"}}
      reuse = {:reuse, %{reused: 1, recorded_ms: 10}}

      for event <- [boot_lane, reuse],
          object <- EventStream.objects(event, "20261123T150102Z-7f3a", 5, @opts) do
        line = decode(Jason.encode!(object))
        Contract.assert_valid(schema, "event." <> line["event"], line)
      end

      assert Enum.sort(Enum.uniq(seen ++ ~w(boot_lane reuse))) ==
               Enum.sort(Contract.enum(schema, "event_name"))
    end
  end

  describe "the check document" do
    test "of every kind of run matches the schema", %{schema: schema} do
      for {_kind, run} <- runs() do
        checked = %{
          mutants: Enum.filter(run.mutants, &run.results[&1.id]),
          results: run.results
        }

        Contract.assert_valid(schema, "check", Check.report(:agent, checked))
      end
    end
  end

  describe "the error document" do
    test "of every category matches the schema, on stdout and in --output", %{schema: schema} do
      for error <- errors(schema) do
        code = ExitCode.of(error)
        assert code == if(error.type == :infrastructure, do: 3, else: 2)
        document = Jason.encode!(CLI.error_document(error, code))
        Contract.assert_valid(schema, "error", document)
        assert CLI.error_output(error, :agent) == [document, ?\n]
        assert CLI.error_output(error, :json) == [document, ?\n]
      end
    end

    test "and its stderr lines match their golden files", %{schema: schema} do
      errors = errors(schema)
      documents = Enum.map(errors, &[Jason.encode!(CLI.error_document(&1, ExitCode.of(&1))), ?\n])
      assert_golden("errors.ndjson", documents)

      assert_golden(
        "errors.stderr.txt",
        Enum.map(errors, &[Enum.join(CLI.error_lines(&1), "\n"), "\n\n"])
      )
    end
  end

  describe "mutants.ndjson" do
    @tag :tmp
    test "has a line of the schema for each mutant, as its golden file", %{
      schema: schema,
      tmp_dir: dir
    } do
      {:ok, :created} = Layout.ensure(dir)

      for {kind, run} <- runs() do
        run = %{run | id: "20261123T150102Z-7f3#{index(kind)}"}
        :ok = Runs.write(dir, run)

        lines =
          dir |> Layout.mutants_file(run.id) |> File.read!() |> String.split("\n", trim: true)

        assert length(lines) == length(run.mutants)
        for line <- lines, do: Contract.assert_valid(schema, "mutants_line", line)
      end

      :ok = Runs.write(dir, Fixtures.harness_run(1, version: "0.0.0-test"))
      run_id = Fixtures.run().id
      assert_golden("mutants.ndjson", File.read!(Layout.mutants_file(dir, run_id)))
    end
  end

  describe "the MTE report (--format json)" do
    test "carries Juggernaut's objects as the schema says", %{schema: schema} do
      for {_kind, run} <- runs() do
        report = decode(MTE.render(run, @opts))
        Contract.assert_valid(schema, "mte_run", report["juggernaut"])

        for {_file, %{"mutants" => mutants}} <- report["files"],
            mutant <- mutants,
            do: Contract.assert_valid(schema, "mte_mutant", mutant["juggernaut"])
      end
    end

    test "says what kind of exit 3 a run's harness errors made (HOL-195)" do
      report = decode(MTE.render(Fixtures.harness_run(2), @opts))

      assert %{"exit_code" => 3, "verdict" => "error", "error" => %{"category" => "control"}} =
               report["juggernaut"]
    end
  end

  defp index(kind), do: Enum.find_index(Keyword.keys(runs()), &(&1 == kind))

  defp strings(atoms), do: Enum.map(atoms, &Atom.to_string/1)

  defp decode(iodata), do: iodata |> IO.iodata_to_binary() |> Jason.decode!()

  defp stream(run) do
    run
    |> Fixtures.events()
    |> Enum.map(fn {t_ms, event} ->
      EventStream.lines(event, run.id, t_ms, Keyword.put(@opts, :report, true))
    end)
    |> IO.iodata_to_binary()
    |> String.split("\n", trim: true)
    |> Enum.map(&Jason.decode!/1)
  end

  @known ~w($schema $id $ref title description examples type required properties
            additionalProperties items enum const pattern minimum maximum uniqueItems
            definitions)

  # Every keyword of a schema object the check does not know, wherever it is.
  defp unknown_keywords(schema) when is_map(schema) do
    own = Map.keys(schema) -- @known

    nested =
      Enum.flat_map(schema, fn
        {key, map} when key in ["properties", "definitions"] ->
          Enum.flat_map(Map.values(map), &unknown_keywords/1)

        {key, value} when key in ["items", "additionalProperties"] and is_map(value) ->
          unknown_keywords(value)

        _other ->
          []
      end)

    own ++ nested
  end

  # Every `$ref` that names no definition.
  defp unresolved_refs(%{"$ref" => "#/definitions/" <> name}, root),
    do: if(Map.has_key?(root["definitions"], name), do: [], else: [name])

  defp unresolved_refs(map, root) when is_map(map),
    do: Enum.flat_map(Map.values(map), &unresolved_refs(&1, root))

  defp unresolved_refs(list, root) when is_list(list),
    do: Enum.flat_map(list, &unresolved_refs(&1, root))

  defp unresolved_refs(_value, _root), do: []
end
