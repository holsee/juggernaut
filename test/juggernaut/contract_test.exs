defmodule Juggernaut.ContractTest do
  @moduledoc """
  The contract of the documents agents read (HOL-205): every document the schema in the
  agent output guide defines is checked against it, from fixture runs of each exit (pass,
  fail, incomplete, error) and of every value the schema lists; the guide's examples are
  checked too; the schema's enumerations follow the code's; every schema property and
  value is carried by some document, so none is dead or untested; the exit codes come
  from `Juggernaut.Verdict`, the stream's order and the mutation-testing-elements status
  of each status are as the guide says; and golden files pin the documents of each exit.
  A field change fails here, so it is made on purpose, with the guide.
  """
  use Juggernaut.UnitCase, async: true

  import Juggernaut.Golden
  import Juggernaut.MutatorHelpers

  alias Juggernaut.CLI
  alias Juggernaut.CLI.ExitCode
  alias Juggernaut.Config
  alias Juggernaut.Contract
  alias Juggernaut.Error
  alias Juggernaut.Fixtures
  alias Juggernaut.Mutant
  alias Juggernaut.Operators.Catalog
  alias Juggernaut.Peer.Boot
  alias Juggernaut.Phase
  alias Juggernaut.Plan
  alias Juggernaut.Result
  alias Juggernaut.Run
  alias Juggernaut.SchemaCheck
  alias Juggernaut.Store.Layout
  alias Juggernaut.Store.Lock
  alias Juggernaut.Store.Runs
  alias Juggernaut.Summary
  alias Juggernaut.TestRef
  alias Juggernaut.Triage
  alias Juggernaut.Verdict
  alias Juggernaut.View
  alias Juggernaut.View.Agent
  alias Juggernaut.View.DryRun
  alias Juggernaut.View.Explain
  alias Juggernaut.View.MTE
  alias Juggernaut.View.Stream, as: EventStream
  alias Mix.Tasks.Juggernaut.Check

  @opts [sources: Fixtures.sources(), test_files: Fixtures.test_files()]

  # Every kind of run the fixtures build: one of each exit and of each list a run holds,
  # and `rich`, which carries every value the schema lists.
  defp runs do
    [
      pass: Fixtures.pass_run(version: "0.0.0-test"),
      incomplete: Fixtures.run(version: "0.0.0-test"),
      harness_error: Fixtures.harness_run(1, version: "0.0.0-test"),
      harness_errors: Fixtures.harness_run(3, version: "0.0.0-test"),
      unproven: Fixtures.unproven_run(version: "0.0.0-test"),
      harness_and_unproven: Fixtures.harness_and_unproven_run(version: "0.0.0-test"),
      invalid: Fixtures.invalid_run(3, version: "0.0.0-test", limits: 2),
      later: Fixtures.later_run(),
      loop: Fixtures.loop_run(),
      followed: Fixtures.followed_run(version: "0.0.0-test"),
      rich: Fixtures.rich_run(version: "0.0.0-test")
    ]
  end

  defp opts(:rich), do: Fixtures.rich_options()
  defp opts(_kind), do: @opts

  # The guide's table of error categories: category to its `retry` (`true` or `false`,
  # or `:either` where it depends on the cause).
  defp retries do
    [table] =
      Regex.run(~r/\| `category` \| `retry` \| Cause \|\n\| --- .*?\n(.*?)\n\n/s, guide(),
        capture: :all_but_first
      )

    for line <- String.split(table, "\n"),
        [names, retry] =
          Regex.run(~r/^\| ((?:`\w+`(?:, )?)+) \| (`true`|`false`|`true` for .*?|.*?) \|/, line,
            capture: :all_but_first
          ),
        [name] <- Regex.scan(~r/`(\w+)`/, names, capture: :all_but_first),
        into: %{} do
      {name,
       case retry do
         "`true`" -> true
         "`false`" -> false
         _either -> :either
       end}
    end
  end

  # One error of each category, as `Juggernaut.Error` builds them, with the guide's retry.
  defp errors(schema) do
    retries = retries()

    Enum.flat_map(Contract.enum(schema, "error_category"), fn category ->
      case category do
        "usage" ->
          [Error.usage("no such flag --nope", %{flag: "--nope"})]

        "config" ->
          [Error.config("core must be a list", %{file: ".juggernaut.exs"}), unmatched_core()]

        other ->
          retry = retries[other] in [true, :either]
          [Error.infrastructure("the #{other} failed", %{category: other, retry: retry})]
      end
    end)
  end

  # HOL-186: the config error of a core pattern that names no source file, as a run gets it.
  defp unmatched_core do
    {:ok, config} = Config.load(Path.expand("../fixtures/plain_lib", __DIR__), %{})
    config = %{config | core: ["lib/plain_lib/gone/**", PlainLib.Gone]}
    {:error, error} = Plan.resolve(config, %{kind: :full, ref: nil, files: []})
    error
  end

  defp guide, do: File.read!(Contract.guide())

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

      [table] =
        Regex.run(~r/\| Definition \| Document \|\n(.*?)\n\n/s, guide(), capture: :all_but_first)

      listed =
        ~r/^\| `(\w+)`(?:, `(\w+)`)? \| /m
        |> Regex.scan(table, capture: :all_but_first)
        |> List.flatten()
        |> Enum.reject(&(&1 == ""))

      assert listed == ~w(run error plan check explain event mutants_line mte_run mte_mutant)
      for name <- listed, do: assert(name in names, "no definition #{name}")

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
            {Map.put(doc["summary"], "exit_code", 3.0), "$.summary.exit_code: 3.0 not in"},
            {put_in(doc["summary"], ["error", "category"], "oops"),
             "$.summary.error.category: \"oops\" not in"}
          ] do
        errors = SchemaCheck.errors(schema, "run", %{doc | "summary" => broken})
        assert Enum.any?(errors, &String.starts_with?(&1, message)), inspect(errors)
      end

      [survivor | _] = doc["survivors"]

      for {key, value, message} <- [
            {"verify", "rm -rf lib", "$.survivors[0].verify: \"rm -rf lib\" does not match"},
            {"status", "killed", "$.survivors[0].status: \"killed\" not in"}
          ] do
        broken = %{doc | "survivors" => [Map.put(survivor, key, value)]}
        errors = SchemaCheck.errors(schema, "run", broken)
        assert Enum.any?(errors, &String.starts_with?(&1, message)), inspect(errors)
      end
    end

    test "its exit-code table lists 0 to 3, its error categories the schema's", %{schema: schema} do
      assert Regex.scan(~r/^\| (\d) \| /m, guide(), capture: :all_but_first) == [
               ~w(0),
               ~w(1),
               ~w(2),
               ~w(3)
             ]

      assert Enum.sort(Map.keys(retries())) == Enum.sort(Contract.enum(schema, "error_category"))
    end

    test "every object is closed but those it names as open", %{schema: schema} do
      objects = objects(schema)

      # `error.error` holds the error's details.
      assert for({path, :open} <- objects, do: path) == ["error.error"]

      # Maps keyed by data, whose values are typed.
      assert for({path, :keyed} <- objects, do: path) == [
               "by_operator",
               "event.plan.by_file",
               "summary.score.files",
               "summary.signal_deaths"
             ]

      assert section(guide(), "## Schema") =~
               "`signal_deaths` (by signal name), `score.files` (by file), the\n" <>
                 "  `by_operator` counts of a plan (by operator), and the `by_file` counts of " <>
                 "the stream's\n  `plan` event (by file)"
    end

    test "each copy of the survivor object differs only in its status", %{schema: schema} do
      defs = schema["definitions"]
      survivor = Map.delete(defs["survivor"]["properties"], "status")
      explain = defs["explain_mutant"]["properties"]

      assert Map.take(explain, Map.keys(survivor)) == survivor
      assert defs["survivor"]["required"] -- defs["explain_mutant"]["required"] == []
      assert Enum.sort(defs["explain_mutant"]["required"]) == Enum.sort(Map.keys(explain))
    end
  end

  describe "the schema's enumerations follow the code" do
    test "statuses, kill kinds, selections, controls and test lanes", %{schema: schema} do
      assert Contract.enum(schema, "status") == strings(Result.statuses())
      assert Contract.enum(schema, "kill_kind") == strings(Result.kill_kinds()) ++ [nil]
      assert Contract.enum(schema, "selection") == strings(Result.selections())
      assert Contract.enum(schema, "control") == strings(Result.controls()) ++ [nil]
      assert Contract.enum(schema, "test_lane") == strings(Result.test_lanes()) ++ [nil]

      outcomes = strings(TestRef.outcomes()) ++ [nil]
      assert schema["definitions"]["stored_test"]["properties"]["outcome"]["enum"] == outcomes

      check = schema["definitions"]["check_mutant"]["properties"]["tests_ran"]["items"]
      assert check["properties"]["outcome"]["enum"] == outcomes
    end

    test "how a result is listed among the survivors", %{schema: schema} do
      listed =
        for status <- Result.statuses(),
            kill_kind <- [nil | Result.kill_kinds()],
            timeouts <- [:killed, :survived],
            listed =
              View.survivor_status(
                %Result{mutant_id: "x", status: status, kill_kind: kill_kind},
                timeouts
              ),
            uniq: true,
            do: Atom.to_string(listed)

      assert Enum.sort(listed) == Enum.sort(Contract.enum(schema, "survivor_status"))
    end

    test "the statuses listed as not scored", %{schema: schema} do
      run = Fixtures.rich_run()
      statuses = for {_id, result} <- run.results, uniq: true, do: result.status
      assert Enum.sort(statuses) == Enum.sort(Result.statuses())

      listed =
        for mutant <- decode(Agent.render(run, Fixtures.rich_options()))["not_scored"],
            uniq: true,
            do: mutant["status"]

      assert Enum.sort(listed) == Enum.sort(Contract.enum(schema, "not_scored_status"))
    end

    test "the origins of an unproven mutant", %{schema: schema} do
      assert Contract.enum(schema, "unproven_origin") == strings(Result.origins()) ++ [nil]
    end

    test "verdicts, rules, counts and kill kinds of the summary", %{schema: schema} do
      assert Contract.enum(schema, "verdict") == strings(Summary.verdicts())
      assert Contract.enum(schema, "rule") == strings(Summary.rules())
      defs = schema["definitions"]
      assert defs["run_counts"]["required"] == strings(Summary.count_keys())
      summary = defs["summary"]["properties"]
      assert summary["kill_kinds"]["required"] == strings(Result.kill_kinds())

      misses = summary["reused"]["properties"]["miss"]["properties"]["mutants"]["properties"]
      assert Enum.sort(Map.keys(misses)) == Enum.sort(strings(Juggernaut.Cache.misses()))
    end

    test "thresholds, triage states and ignore scopes", %{schema: schema} do
      defs = schema["definitions"]
      per = get_in(Config.Schema.schema().schema, [:thresholds, :keys, :per, :type])
      assert {:in, values} = per

      assert defs["summary"]["properties"]["thresholds"]["properties"]["per"]["enum"] ==
               strings(values)

      states =
        for {hash, core?, entry} <- [
              {"other", false, %{}},
              {"h", true, %{"function_hash" => "h"}},
              {"h", false, %{"function_hash" => "h"}}
            ],
            do: entry |> Triage.state(hash, core?) |> Atom.to_string()

      assert Enum.sort(states) == Enum.sort(defs["triage_claim"]["properties"]["state"]["enum"])

      code = """
      # mutare:ignore-file[arithmetic] generated
      def f(a), do: a + 1 # mutare:ignore[arithmetic] adding is fine
      # mutare:ignore-start[arithmetic] a region
      def g(a), do: a + 2
      # mutare:ignore-end
      def h(a), do: a + 3
      """

      scopes =
        for m <- mutate(module(code), families: [:arithmetic]).mutants,
            uniq: true,
            do: Atom.to_string(m.ignore.scope)

      assert Enum.sort(scopes) == Enum.sort(defs["ignore"]["properties"]["scope"]["enum"])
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

    test "a mutant's harness error has one of the schema's categories, the guide's retry",
         %{schema: schema} do
      reasons = [
        nil,
        "FATAL 53300 (too_many_connections)",
        "the sandbox lost 1 files the workers boot from by the end of x's job",
        "no worker left to run the job",
        "the control's worker died by SIGKILL",
        "test fails without the mutant: test/x_test.exs:1",
        "something else"
      ]

      retries = retries()
      categorized = Enum.map(reasons, &Error.reason_category/1)

      for {category, retry} <- categorized,
          retries[category] in [true, false],
          do: assert(retry == retries[category], "#{category}: #{retry}")

      categories = categorized |> Enum.map(&elem(&1, 0)) |> Enum.uniq()
      assert Enum.sort(categories) == Enum.sort(Contract.enum(schema, "harness_category"))
    end

    @tag :source_corpus
    test "every category Error.reason_category/1 can give is in the schema", %{schema: schema} do
      [body] =
        Regex.run(
          ~r/def reason_category\(nil\).*?\n  end\n/s,
          File.read!("lib/juggernaut/error.ex")
        )

      given =
        for [category] <-
              Regex.scan(~r/\{"(\w+)", (?:true|false)\}/, body, capture: :all_but_first),
            uniq: true,
            do: category

      assert Enum.sort(given) == Enum.sort(Contract.enum(schema, "harness_category"))
    end

    @tag :tmp
    test "a held lock is the guide's lock error", %{schema: schema, tmp_dir: dir} do
      {:ok, :created} = Layout.ensure(dir)
      identity = [os_pid: "100", host: "box", alive?: fn _ -> true end]
      {:ok, _lock} = Lock.acquire(dir, "run-1", identity)
      {:error, error} = Lock.acquire(dir, "run-2", Keyword.put(identity, :os_pid, "200"))

      assert {error.category, error.retry} == {"lock", retries()["lock"]}
      code = ExitCode.of(error)
      assert code == 3
      Contract.assert_valid(schema, "error", Jason.encode!(CLI.error_document(error, code)))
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

  describe "the documents of the fixture runs" do
    @tag :tmp
    test "carry every property and every value of the schema", %{schema: schema, tmp_dir: dir} do
      documents = documents(schema, dir)
      for {name, document} <- documents, do: Contract.assert_valid(schema, name, document)

      assert Contract.uncovered(schema, documents) == %{
               properties: [],
               values: %{},
               definitions: []
             }
    end
  end

  describe "the run document" do
    test "of every kind of run matches the schema", %{schema: schema} do
      for {kind, run} <- runs() do
        Contract.assert_valid(schema, "run", Agent.render(run, opts(kind)))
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

    @tag :tmp
    test "has the verdict and exit code Juggernaut.Verdict gives, as the guide's table says",
         %{tmp_dir: dir} do
      File.mkdir_p!(Path.join(dir, "lib"))
      {:ok, config} = Config.load(dir, %{})

      # The guide's exit codes: 0 a pass, 1 a fail or an incomplete run, 3 harness errors.
      allowed = %{"pass" => 0, "fail" => 1, "incomplete" => 1, "error" => 3}

      verdicts =
        for {kind, run} <- runs() do
          summary = Verdict.summarize(run.mutants, run.results, config, lane: run.lane)

          summary = %{
            run.summary
            | verdict: summary.verdict,
              exit_code: summary.exit_code,
              failures: summary.failures
          }

          document = decode(Agent.render(%{run | summary: summary}, opts(kind)))["summary"]
          assert document["exit_code"] == allowed[document["verdict"]], "#{kind}"
          assert ExitCode.combine([document["exit_code"]]) == document["exit_code"]
          document["verdict"]
        end

      assert Enum.sort(Enum.uniq(verdicts)) == Enum.sort(Map.keys(allowed))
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
      for {kind, run} <- runs(), line <- stream(kind, run) do
        Contract.assert_valid(schema, "event", line)
        Contract.assert_valid(schema, "event." <> line["event"], line)
      end
    end

    test "has every event the schema names", %{schema: schema} do
      seen = for {kind, run} <- runs(), line <- stream(kind, run), uniq: true, do: line["event"]
      assert Enum.sort(seen) == Enum.sort(Contract.enum(schema, "event_name"))
    end

    test "starts with run_started, puts each survivor after its mutant, ends with the report" do
      for {kind, run} <- runs() do
        lines = stream(kind, run)
        events = Enum.map(lines, & &1["event"])

        assert hd(events) == "run_started"
        assert Enum.take(events, -2) == ~w(run_finished report)
        assert Enum.count(events, &(&1 in ~w(run_started run_finished report))) == 3

        survivors = decode(Agent.render(run, opts(kind)))["survivors"]

        for {%{"event" => "survivor"} = line, i} <- Enum.with_index(lines) do
          before = Enum.at(lines, i - 1)
          assert before["event"] == "mutant"
          assert before["id"] == line["survivor"]["id"]
        end

        streamed = for %{"event" => "survivor"} = line <- lines, do: line["survivor"]["id"]
        assert Enum.sort(streamed) == Enum.sort(Enum.map(survivors, & &1["id"]))
      end
    end

    test "says in run_finished what the report's summary says", %{schema: schema} do
      for {kind, run} <- runs() do
        lines = stream(kind, run)
        [finished] = for %{"event" => "run_finished"} = line <- lines, do: line

        [%{"document" => %{"summary" => summary}}] =
          for %{"event" => "report"} = l <- lines, do: l

        Contract.assert_valid(schema, "event.run_finished", finished)

        assert Map.take(finished, ~w(verdict exit_code error counts durations_ms)) ==
                 Map.take(summary, ~w(verdict exit_code error counts durations_ms))
      end
    end
  end

  describe "the check document" do
    test "of every kind of run matches the schema", %{schema: schema} do
      for {_kind, run} <- runs() do
        Contract.assert_valid(schema, "check", Check.report(:agent, checked(run)))
      end
    end
  end

  describe "unfinished_run (HOL-608)" do
    @unfinished [
      %{run_id: "20261124T090000Z-0b0b", started_at: "2026-11-24T09:00:00Z", state: :stopped},
      %{run_id: "20261124T090000Z-0b0b", started_at: "2026-11-24T09:00:00Z", state: :unknown}
    ]

    # The documents of a task that read `run` after a later run left no record.
    defp after_unfinished(run) do
      for unfinished <- @unfinished,
          opts = [unfinished_run: unfinished] ++ @opts,
          checked = Map.put(checked(run), :unfinished_run, unfinished),
          document <- [
            {"check", decode(Check.report(:agent, checked))},
            {"explain", decode(Explain.render(:agent, run, hd(run.mutants), opts))},
            {"mte_run", decode(Check.report(:json, checked))["juggernaut"]}
          ],
          do: document
    end

    test "is in each document that can hold it, as the schema says", %{schema: schema} do
      for {name, document} <- after_unfinished(Fixtures.run()) do
        Contract.assert_valid(schema, name, document)
        assert %{"run_id" => "20261124T090000Z-0b0b"} = document["unfinished_run"]
      end
    end
  end

  describe "the plan and explain documents" do
    test "of every kind of run match the schema", %{schema: schema} do
      for {kind, run} <- runs() do
        Contract.assert_valid(schema, "plan", Jason.encode!(plan(run, nil)))

        for mutant <- run.mutants,
            do:
              Contract.assert_valid(
                schema,
                "explain",
                Explain.render(:agent, run, mutant, opts(kind))
              )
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
        lines = mutants_lines(dir, kind, run)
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
      for {kind, run} <- runs() do
        report = decode(MTE.render(run, opts(kind)))
        Contract.assert_valid(schema, "mte_run", report["juggernaut"])

        for {_file, %{"mutants" => mutants}} <- report["files"],
            mutant <- mutants,
            do: Contract.assert_valid(schema, "mte_mutant", mutant["juggernaut"])
      end
    end

    test "gives each status the guide's mutation-testing-elements status" do
      [table] =
        Regex.run(~r/\| `status` \| `--format json` .*?\n\| --- .*?\n(.*?)\n\n/s, guide(),
          capture: :all_but_first
        )

      rows =
        for line <- String.split(table, "\n") do
          [status, mte, scored] =
            Regex.run(~r/^\| `(\w+)` \| (.*?) \| (yes|no) \|$/, line, capture: :all_but_first)

          {String.to_existing_atom(status), mte, scored == "yes"}
        end

      assert Enum.map(rows, &elem(&1, 0)) == Result.statuses()

      for {status, mte, scored?} <- rows do
        assert Result.scored?(status) == scored?, "#{status}"

        case Regex.scan(~r/`(\w+)`/, mte, capture: :all_but_first) do
          [[plain]] ->
            assert MTE.status(%Result{mutant_id: "x", status: status}) == plain, "#{status}"

          # `Killed`, or `Timeout` when `kill_kind` is `timeout`.
          [[plain], [timeout], ["kill_kind"], ["timeout"]] ->
            assert MTE.status(%Result{mutant_id: "x", status: status, kill_kind: :assertion}) ==
                     plain

            assert MTE.status(%Result{mutant_id: "x", status: status, kill_kind: :timeout}) ==
                     timeout
        end
      end
    end

    test "says what kind of exit 3 a run's harness errors made (HOL-195)" do
      report = decode(MTE.render(Fixtures.harness_run(2), @opts))

      assert %{"exit_code" => 3, "verdict" => "error", "error" => %{"category" => "control"}} =
               report["juggernaut"]
    end
  end

  # Every document of the fixture runs, `{definition, decoded}`: the agent, plan, explain,
  # check, MTE and stored documents of each run, its stream, and the error documents.
  defp documents(schema, dir) do
    {:ok, :created} = Layout.ensure(dir)

    runs =
      Enum.flat_map(runs(), fn {kind, run} ->
        mte = decode(MTE.render(run, opts(kind)))

        [{"run", decode(Agent.render(run, opts(kind)))}] ++
          for(line <- stream(kind, run), do: {"event." <> line["event"], line}) ++
          for(line <- stream(kind, run), do: {"event", line}) ++
          [{"check", decode(Check.report(:agent, checked(run)))}] ++
          for(
            m <- run.mutants,
            do: {"explain", decode(Explain.render(:agent, run, m, opts(kind)))}
          ) ++
          for(line <- mutants_lines(dir, kind, run), do: {"mutants_line", Jason.decode!(line)}) ++
          [{"mte_run", mte["juggernaut"]}] ++
          for {_file, %{"mutants" => mutants}} <- mte["files"],
              mutant <- mutants,
              do: {"mte_mutant", mutant["juggernaut"]}
      end)

    estimate = %{
      runs: 2,
      per_mutant_ms: %{p50: 50, min: 40, max: 60},
      fixed_ms: 2_000,
      wall_ms: %{p50: 2_300, min: 2_240, max: 2_360}
    }

    plans =
      for {run, estimate, limit} <- [
            {Fixtures.run(), nil, :none},
            {Fixtures.rich_run(scope: %{kind: :full, ref: nil, files: []}), estimate, 3}
          ],
          do: {"plan", decode(Jason.encode!(plan(run, estimate, limit)))}

    errors =
      for error <- errors(schema),
          do: {"error", decode(Jason.encode!(CLI.error_document(error, ExitCode.of(error))))}

    runs ++ after_unfinished(Fixtures.run()) ++ plans ++ errors
  end

  defp plan(run, estimate, limit \\ :none) do
    files = run.mutants |> Enum.map(& &1.file) |> Enum.uniq()

    inventory = %{
      mutants: run.mutants,
      files: for(file <- files, do: %{path: file, compile_time: 1}),
      errors: [],
      warnings: [
        %{code: :unused, message: "mutare:ignore ignores nothing", file: hd(files), line: 3}
      ]
    }

    DryRun.document(%{
      lane: run.lane,
      scope: run.scope,
      inventory: inventory,
      size: %{mutants: length(run.mutants), plan_limit: limit, estimate: estimate}
    })
  end

  defp checked(run),
    do: %{mutants: Enum.filter(run.mutants, &run.results[&1.id]), results: run.results}

  defp mutants_lines(dir, kind, run) do
    run = %{run | id: "20261123T150102Z-7f3#{index(kind)}"}
    :ok = Runs.write(dir, run)
    dir |> Layout.mutants_file(run.id) |> File.read!() |> String.split("\n", trim: true)
  end

  defp index(kind), do: Enum.find_index(Keyword.keys(runs()), &(&1 == kind))

  defp strings(atoms), do: Enum.map(atoms, &Atom.to_string/1)

  defp decode(iodata), do: iodata |> IO.iodata_to_binary() |> Jason.decode!()

  defp section(text, heading) do
    [_before, rest] = String.split(text, heading <> "\n", parts: 2)
    rest |> String.split("\n## ", parts: 2) |> hd()
  end

  # The stream of `run`, as `--stream --format agent` writes it. Beside the fixture's
  # events, the rich run has a worker that went down, a boot lane and a reuse.
  defp stream(kind, run) do
    extra =
      if kind == :rich,
        do: [
          {6_000,
           {:worker, %{worker: 3, state: :down, reason: "killed by SIGKILL", duration_ms: nil}}},
          {6_100, {:boot_lane, %{mutants: 2, concurrency: 1, reason: "boot set"}}}
        ],
        else: []

    [started | rest] = Fixtures.events(run)

    [started | extra ++ rest]
    |> Enum.map(fn {t_ms, event} ->
      EventStream.lines(event, run.id, t_ms, Keyword.put(opts(kind), :report, true))
    end)
    |> IO.iodata_to_binary()
    |> String.split("\n", trim: true)
    |> Enum.map(&Jason.decode!/1)
  end

  # Every keyword of a schema object the check does not know, wherever it is.
  defp unknown_keywords(schema) when is_map(schema) do
    own = Map.keys(schema) -- SchemaCheck.keywords()

    nested =
      Enum.flat_map(schema, fn
        {key, map} when key in ["properties", "definitions"] ->
          Enum.flat_map(Map.values(map), &unknown_keywords/1)

        {key, value} when key in ["items", "additionalProperties"] and is_map(value) ->
          unknown_keywords(value)

        {"anyOf", schemas} ->
          Enum.flat_map(schemas, &unknown_keywords/1)

        _other ->
          []
      end)

    own ++ nested
  end

  # Each object of the schema that takes keys it does not list, `{path, :open}` (any key,
  # any value) or `{path, :keyed}` (any key, its value typed), in path order. `event`, the
  # envelope every event line shares, is left out: `event.<name>` closes each one.
  defp objects(schema) do
    schema["definitions"]
    |> Map.delete("event")
    |> Enum.flat_map(fn {name, definition} -> objects(definition, name) end)
    |> Enum.sort()
  end

  defp objects(%{} = node, path) do
    object? = node["type"] == "object" or (is_list(node["type"]) and "object" in node["type"])

    own =
      case node["additionalProperties"] do
        false -> []
        %{} when object? -> [{path, :keyed}]
        _any when object? -> [{path, :open}]
        _any -> []
      end

    nested =
      Enum.flat_map(Map.get(node, "properties", %{}), fn {key, sub} ->
        objects(sub, "#{path}.#{key}")
      end) ++
        case node do
          %{"items" => %{} = items} -> objects(items, path <> "[]")
          _other -> []
        end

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
