defmodule Mix.Tasks.JuggernautTasksTest do
  # Mix.shell/1 is global, so these tests run serially.
  use Juggernaut.UnitCase, async: false

  alias Juggernaut.CLI
  alias Juggernaut.Error
  alias Juggernaut.Fixtures
  alias Juggernaut.Store
  alias Juggernaut.Store.Layout
  alias Juggernaut.Store.Lock
  alias Juggernaut.Store.Runs
  alias Juggernaut.View.Github
  alias Mix.Tasks.Juggernaut, as: RunTask
  alias Mix.Tasks.Juggernaut.Check
  alias Mix.Tasks.Juggernaut.Explain
  alias Mix.Tasks.Juggernaut.Profile

  @moduletag :tmp

  defmodule ContextTask do
    @moduledoc false
    @behaviour Juggernaut.CLI.Task

    @impl true
    def cli, do: [options: [], positional: {0, 1}]

    @impl true
    def execute(_opts, _args, ctx) do
      send(self(), {:ctx, ctx})
      :ok
    end
  end

  defmodule RaisingTask do
    @moduledoc false
    @behaviour Juggernaut.CLI.Task

    @impl true
    def cli,
      do: [options: [format: Juggernaut.CLI.format_option([:human, :agent])], positional: {0, 0}]

    @impl true
    def execute(_opts, [], _ctx), do: File.write!("/proc/juggernaut-test/out.json", "{}")
  end

  defmodule ProbeFailingTask do
    @moduledoc false
    @behaviour Juggernaut.CLI.Task

    @impl true
    def cli,
      do: [
        options: [
          format: Juggernaut.CLI.format_option([:human, :agent, :json]),
          output: [type: :string, value: "PATH", doc: "Also write the error to PATH."]
        ],
        positional: {0, 0}
      ]

    @impl true
    def report_error(opts, error), do: RunTask.report_error(opts, error)

    @impl true
    def execute(_opts, [], _ctx) do
      {:error,
       Juggernaut.Error.infrastructure(
         "the coverage probe failed on test/a_test.exs (worker 1): tests fail",
         %{
           category: "probe",
           retry: false,
           phase: "probe",
           reason: "tests_failed",
           tests: [~s({A, :"test 1"})],
           failures: [%{test: ~s({A, :"test 1"}), message: "fatal: not a git repository"}],
           hint: "the probe runs the tests in the sandbox"
         }
       )}
    end
  end

  @tasks [
    {Mix.Tasks.Juggernaut, [], nil},
    {Mix.Tasks.Juggernaut.Check, ["4be1c09"], nil},
    {Mix.Tasks.Juggernaut.Explain, ["4be1c09"], nil},
    {Mix.Tasks.Juggernaut.Survivors, [], nil},
    {Mix.Tasks.Juggernaut.History, [], nil},
    {Mix.Tasks.Juggernaut.Profile, [], nil},
    {Mix.Tasks.Juggernaut.Compare, ["latest", "latest~1"], nil},
    {Mix.Tasks.Juggernaut.Report, [], nil},
    {Mix.Tasks.Juggernaut.Triage, ["--list"], nil},
    {Mix.Tasks.Juggernaut.Server, ["--status"], nil}
  ]

  setup %{tmp_dir: dir} do
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(Mix.Shell.IO) end)
    File.mkdir_p!(Path.join(dir, "lib"))
    %{ctx: %{env: %{}, root: dir, progress: fn _line -> :ok end}}
  end

  defp errors do
    receive do
      {:mix_shell, :error, [message]} -> [message | errors()]
    after
      0 -> []
    end
  end

  defp infos do
    receive do
      {:mix_shell, :info, [message]} -> [message | infos()]
    after
      0 -> []
    end
  end

  describe "every task" do
    test "an unknown flag is exit 2 with the flag named on stderr", %{ctx: ctx} do
      for {task, args, _slice} <- @tasks do
        assert CLI.run(task, args ++ ["--bogus"], ctx) == 2, inspect(task)
        assert errors() == ["error: unknown option --bogus"]
      end
    end

    test "--help prints the task's documentation and exits 0", %{ctx: ctx} do
      for {task, _args, _slice} <- @tasks do
        assert CLI.run(task, ["--help"], ctx) == 0
        assert [help] = infos()
        assert help =~ "mix #{Mix.Task.task_name(task)}"
        assert help =~ "## Options"
        assert help =~ "## Exit codes"
      end
    end

    test "has a short doc", %{ctx: _ctx} do
      for {task, _args, _slice} <- @tasks do
        assert is_binary(Mix.Task.shortdoc(task)), inspect(task)
      end
    end

    test "errors are one JSON document on stdout with --format agent, and a line on stderr", %{
      ctx: ctx
    } do
      assert CLI.run(Check, ["x", "--format", "agent", "--bogus"], ctx) == 2
      assert errors() == ["error: unknown option --bogus"]
      assert [json] = infos()

      assert json ==
               ~s({"format":1,"kind":"error","exit_code":2,"error":{"type":"usage","message":"unknown option --bogus","category":"usage","retry":false,"option":"--bogus"}})
    end

    test "JUGGERNAUT_FORMAT selects the format, and is ignored where not offered", %{ctx: ctx} do
      ctx = %{ctx | env: %{"JUGGERNAUT_FORMAT" => "agent"}}
      assert CLI.run(Mix.Tasks.Juggernaut.Explain, ["x"], ctx) == 2
      assert [json] = infos()
      assert Jason.decode!(json)["error"]["message"] == "no runs recorded yet"
      assert errors() == ["error: no runs recorded yet"]

      assert CLI.run(Mix.Tasks.Juggernaut.History, [], ctx) == 0
      assert errors() == []
      assert infos() == ["No runs recorded that match."]
    end

    test "a parse error ignores a JUGGERNAUT_FORMAT the task does not offer", %{ctx: ctx} do
      ctx = %{ctx | env: %{"JUGGERNAUT_FORMAT" => "agent"}}
      assert CLI.run(Mix.Tasks.Juggernaut.History, ["--bogus"], ctx) == 2
      assert infos() == []
      assert errors() == ["error: unknown option --bogus"]
    end

    # The signals stay untrapped: this is the test VM (`Juggernaut.CLI.Stop`).
    test "main ends the Mix task with the exit code", %{ctx: _ctx} do
      untrapped = [trap: fn _signal, _fun -> {:error, :not_sup} end]
      assert catch_exit(CLI.main(Explain, ["--bogus"], untrapped)) == {:shutdown, 2}
      assert CLI.main(Explain, ["--help"], untrapped) == :ok
    end

    test "main gives the task this VM's directory, environment and terminal" do
      untrapped = [trap: fn _signal, _fun -> {:error, :not_sup} end]
      assert CLI.main(__MODULE__.ContextTask, ["x"], untrapped) == :ok

      assert_received {:ctx, ctx}

      assert ctx == %{
               argv: ["x"],
               root: File.cwd!(),
               env: System.get_env(),
               ansi: IO.ANSI.enabled?(),
               tty: match?({:ok, _columns}, :io.columns(:standard_error))
             }
    end

    test "an exception in a task is an infrastructure error (exit 3), never a verdict", %{
      ctx: ctx
    } do
      assert CLI.run(__MODULE__.RaisingTask, [], ctx) == 3
      assert [message, retry] = errors()
      assert retry == "category: internal; a retry will not help until the cause is fixed"
      assert message =~ "error: internal error: ** (File.Error) could not write to file"

      assert CLI.run(__MODULE__.RaisingTask, ["--format", "agent"], ctx) == 3
      assert [message, _retry] = errors()
      assert message =~ "error: internal error: ** (File.Error)"
      assert [json] = infos()

      assert %{
               "kind" => "error",
               "exit_code" => 3,
               "error" => %{
                 "type" => "infrastructure",
                 "category" => "internal",
                 "retry" => false,
                 "exception" => "File.Error"
               }
             } = Jason.decode!(json)
    end

    test "an error with a hint prints it after the error, in every format", %{ctx: ctx} do
      assert CLI.run(__MODULE__.ProbeFailingTask, [], ctx) == 3
      assert infos() == []

      assert errors() == [
               "error: the coverage probe failed on test/a_test.exs (worker 1): tests fail",
               "hint: the probe runs the tests in the sandbox",
               "category: probe; a retry will not help until the cause is fixed"
             ]

      for format <- ~w(agent json) do
        assert CLI.run(__MODULE__.ProbeFailingTask, ["--format", format], ctx) == 3
        assert [_error, "hint: the probe runs the tests in the sandbox", _retry] = errors()
        assert [json] = infos()

        assert %{
                 "exit_code" => 3,
                 "error" => %{
                   "type" => "infrastructure",
                   "category" => "probe",
                   "retry" => false,
                   "reason" => "tests_failed",
                   "tests" => [~s({A, :"test 1"})],
                   "failures" => [
                     %{"test" => ~s({A, :"test 1"}), "message" => "fatal: not a git repository"}
                   ]
                 }
               } = Jason.decode!(json)
      end
    end
  end

  describe "mix juggernaut --output" do
    test "a document that cannot be written is an infrastructure error naming the path", %{
      ctx: ctx
    } do
      path = Path.join([ctx.root, "missing", "run.json"])

      assert {:error, %Error{type: :infrastructure, message: message}} =
               RunTask.write_output(path, fn -> "{}" end)

      assert message =~ "cannot write #{path}"
      refute File.exists?(path)
    end

    test "a document is written in full, and no path writes nothing", %{ctx: ctx} do
      path = Path.join(ctx.root, "run.json")
      assert RunTask.write_output(path, fn -> ["{", "}"] end) == :ok
      assert File.read!(path) == "{}"
      assert RunTask.write_output(nil, fn -> flunk("rendered") end) == :ok
    end

    test "a finished run writes the document stdout holds", %{ctx: ctx} do
      path = Path.join(ctx.root, "run.json")
      assert CLI.run(RunTask, ["--full", "--format", "agent", "--output", path], ctx) == 0
      assert [json] = infos()
      assert File.read!(path) == json <> "\n"
      assert Jason.decode!(json)["summary"]["verdict"] == "pass"
    end

    # A run killed on the way (SIGKILL, the OOM killer) writes nothing: what an earlier run
    # left must be gone (the file emptied) before the config is read, the first thing that can take long.
    test "the previous run's document is gone before the run starts", %{ctx: ctx} do
      path = Path.join(ctx.root, "run.json")
      seen = Path.join(ctx.root, "seen")
      File.write!(path, "the previous run's document")

      File.write!(Path.join(ctx.root, ".juggernaut.exs"), """
      File.write!(#{inspect(seen)}, File.read!(#{inspect(path)}) <> ".")
      []
      """)

      assert CLI.run(RunTask, ["--full", "--format", "agent", "--output", path], ctx) == 0
      assert File.read!(seen) == "."
      assert Jason.decode!(File.read!(path))["summary"]["verdict"] == "pass"
    end

    test "a file that cannot be emptied ends the run before it starts", %{
      ctx: ctx
    } do
      File.write!(Path.join(ctx.root, ".juggernaut.exs"), "raise \"the config was read\"")
      argv = ["--full", "--format", "agent", "--output", "/proc/sys/kernel/ostype"]
      assert CLI.run(RunTask, argv, ctx) == 3

      assert ["error: cannot write /proc/sys/kernel/ostype: " <> _, "category: filesystem; " <> _] =
               errors()
    end

    # Its client emptied the file before it asked, and may be reading the document of a job
    # that ended while this one waited.
    test "a server's job leaves the file until it writes it", %{ctx: ctx} do
      path = Path.join(ctx.root, "run.json")
      seen = Path.join(ctx.root, "seen")
      File.write!(path, "the run before it")

      File.write!(Path.join(ctx.root, ".juggernaut.exs"), """
      File.write!(#{inspect(seen)}, File.read!(#{inspect(path)}))
      [workers: 0]
      """)

      job = Map.put(ctx, :pool, fn _request -> flunk("no pool is needed") end)
      assert CLI.run(RunTask, ["--full", "--output", path], job) == 2
      assert File.read!(seen) == "the run before it"
    end

    test "a command line the scope refuses is told in the file, server or not", %{ctx: ctx} do
      path = Path.join(ctx.root, "run.txt")
      argv = ["--full", "--output", path, "lib/a.ex"]
      assert CLI.run(RunTask, argv, ctx) == 2
      assert File.read!(path) == "error: files cannot be combined with --full\n"
    end

    test "--dry-run, which writes no document, leaves the file", %{ctx: ctx} do
      path = Path.join(ctx.root, "run.json")
      File.write!(path, "the previous run's document")
      assert CLI.run(RunTask, ["--full", "--dry-run", "--output", path], ctx) == 0
      assert File.read!(path) == "the previous run's document"
    end

    test "an infrastructure error replaces the file with the error document", %{ctx: ctx} do
      path = Path.join(ctx.root, "run.json")
      File.write!(path, "the previous run's document")
      # Another run, alive on this host, holds the checkout lock: exit 3.
      store = Store.root(ctx.root)
      {:ok, _layout} = Layout.ensure(store)
      {:ok, _lock} = Lock.acquire(store, "another-run")

      for format <- ~w(agent json) do
        assert CLI.run(RunTask, ["--full", "--format", format, "--output", path], ctx) == 3
        assert [json] = infos()
        assert [_error, "category: lock; a retry can help"] = errors()
        assert File.read!(path) == json <> "\n"

        assert %{
                 "kind" => "error",
                 "exit_code" => 3,
                 "error" => %{"type" => "infrastructure", "category" => "lock", "retry" => true}
               } = Jason.decode!(json)
      end
    end

    test "a configuration error is written too, as the stderr lines in a text format", %{
      ctx: ctx
    } do
      path = Path.join(ctx.root, "run.md")
      File.write!(Path.join(ctx.root, ".juggernaut.exs"), "[workers: 0]")

      for format <- ~w(human markdown) do
        assert CLI.run(RunTask, ["--format", format, "--output", path], ctx) == 2
        assert [message] = errors()
        assert File.read!(path) == message <> "\n"
      end
    end

    test "in the github format the error is an error annotation", %{ctx: ctx} do
      path = Path.join(ctx.root, "annotations.txt")
      File.write!(Path.join(ctx.root, ".juggernaut.exs"), "[workers: 0]")
      assert CLI.run(RunTask, ["--format", "github", "--output", path], ctx) == 2
      assert [message] = errors()
      assert File.read!(path) =~ ~r/\A::error title=Juggernaut error::error: .+\n\z/
      assert File.read!(path) =~ Github.escape_data(message)
    end

    test "a hint and the category are written after the error", %{ctx: ctx} do
      path = Path.join(ctx.root, "out.txt")
      assert CLI.run(__MODULE__.ProbeFailingTask, ["--output", path], ctx) == 3
      assert [error, hint, retry] = errors()
      assert File.read!(path) == Enum.map_join([error, hint, retry], &(&1 <> "\n"))
    end

    test "an --output path that cannot be written is said once, not written again", %{ctx: ctx} do
      path = Path.join([ctx.root, "missing", "run.json"])
      assert CLI.run(RunTask, ["--full", "--format", "agent", "--output", path], ctx) == 3
      assert [message, "category: filesystem; " <> _no_retry] = errors()
      assert message =~ "error: cannot write #{path}"
      refute File.exists?(path)
    end
  end

  describe "mix juggernaut" do
    test "a bad configuration is exit 2 naming the file", %{ctx: ctx} do
      File.write!(Path.join(ctx.root, ".juggernaut.exs"), "[workers: 0]")
      assert CLI.run(Mix.Tasks.Juggernaut, [], ctx) == 2
      assert [message] = errors()
      assert message =~ "error: .juggernaut.exs: "
      assert message =~ "expected positive integer, got: 0"
    end

    test "credential-like environment variables are refused by name only", %{ctx: ctx} do
      ctx = %{ctx | env: %{"ANTHROPIC_API_KEY" => "sk-secret"}}
      assert CLI.run(Mix.Tasks.Juggernaut, [], ctx) == 2
      assert [message] = errors()
      assert message =~ "ANTHROPIC_API_KEY"
      refute message =~ "sk-secret"
    end

    test "scope flags cannot be combined, with each other or with files (but --since)", %{
      ctx: ctx
    } do
      assert CLI.run(Mix.Tasks.Juggernaut, ~w(--full --since main), ctx) == 2
      assert errors() == ["error: --since and --full cannot be combined"]
      assert CLI.run(Mix.Tasks.Juggernaut, ~w(lib/a.ex --full), ctx) == 2
      assert errors() == ["error: files cannot be combined with --full"]
      assert CLI.run(Mix.Tasks.Juggernaut, ~w(--files lib/a.ex --changed), ctx) == 2
      assert errors() == ["error: --changed and --files cannot be combined"]
    end

    test "a run with nothing to mutate passes and is recorded", %{ctx: ctx} do
      assert CLI.run(Mix.Tasks.Juggernaut, ~w(--full --format agent), ctx) == 0
      assert [json] = infos()
      summary = Jason.decode!(json)["summary"]
      assert summary["verdict"] == "pass" and summary["counts"]["mutants"] == 0
      assert [_run] = Runs.list(Store.root(ctx.root))
    end

    test "a plan over plan_limit is exit 2 with its size, and no run is recorded", %{ctx: ctx} do
      File.write!(Path.join(ctx.root, "lib/a.ex"), "defmodule A do\n  def f(x), do: x + 1\nend\n")
      File.write!(Path.join(ctx.root, ".juggernaut.exs"), "[plan_limit: 1]")

      assert CLI.run(Mix.Tasks.Juggernaut, ~w(--full --format agent), ctx) == 2
      assert [json] = infos()
      assert %{"kind" => "error", "exit_code" => 2, "error" => error} = Jason.decode!(json)
      assert error["type"] == "usage"
      assert error["message"] =~ "more than plan_limit (1)"
      assert error["plan_limit"] == 1
      assert [%{"file" => "lib/a.ex", "mutants" => mutants}] = error["top_files"]
      assert error["mutants"] == mutants and mutants > 1
      assert error["estimate"] == nil
      assert Runs.list(Store.root(ctx.root)) == []
    end

    test "check needs a recorded run to find its ids in", %{ctx: ctx} do
      assert CLI.run(Check, ["4be1c09"], ctx) == 2

      assert errors() == [
               "error: there is no recorded run to check mutants of; run mix juggernaut first"
             ]
    end

    test "check offers json, and a json error is one document on stdout", %{ctx: ctx} do
      assert CLI.run(Check, ~w(4be1c09 --format json), ctx) == 2
      assert [message] = errors()
      assert message =~ "error: there is no recorded run to check"
      assert [json] = infos()
      assert Jason.decode!(json)["error"]["message"] =~ "there is no recorded run to check"
    end

    test "--stream combines only with the human and agent formats", %{ctx: ctx} do
      for format <- ~w(json markdown github) do
        assert CLI.run(Mix.Tasks.Juggernaut, ["--full", "--stream", "--format", format], ctx) == 2
        assert [_ | _] = errors() ++ infos()
      end
    end

    test "every run format writes its document, and only it, on stdout", %{ctx: ctx} do
      assert CLI.run(Mix.Tasks.Juggernaut, ~w(--full --format json), ctx) == 0
      assert [json] = infos()
      assert %{"schemaVersion" => _, "files" => %{}} = Jason.decode!(json)

      assert CLI.run(Mix.Tasks.Juggernaut, ~w(--full --format markdown), ctx) == 0
      assert [markdown] = infos()
      assert markdown =~ "| "

      assert CLI.run(Mix.Tasks.Juggernaut, ~w(--full --format github), ctx) == 0
      assert [github] = infos()
      assert github =~ "::notice"

      assert CLI.run(Mix.Tasks.Juggernaut, ~w(--full), ctx) == 0
      assert Enum.join(infos(), "\n") =~ "PASS"
    end

    test "--stream writes one event per line, ending with the agent document", %{ctx: ctx} do
      assert CLI.run(Mix.Tasks.Juggernaut, ~w(--full --stream --format agent), ctx) == 0
      lines = infos() |> Enum.flat_map(&String.split(&1, "\n"))
      events = Enum.map(lines, &Jason.decode!/1)

      assert Enum.all?(
               events,
               &(&1["v"] == 1 and is_binary(&1["run_id"]) and is_integer(&1["t_ms"]))
             )

      assert hd(events)["event"] == "run_started"

      assert [%{"event" => "run_finished"}, %{"event" => "report", "document" => doc}] =
               Enum.take(events, -2)

      assert doc["summary"]["verdict"] == "pass"
    end

    test "survivors pages a recorded run, and the agent's next command works", %{ctx: ctx} do
      store = Store.root(ctx.root)
      {:ok, :created} = Layout.ensure(store)
      run = Fixtures.run()
      :ok = Runs.write(store, run)

      assert CLI.run(Mix.Tasks.Juggernaut.Survivors, ~w(--per-page 1 --format agent), ctx) == 0
      assert [json] = infos()
      next = Jason.decode!(json)["page"]["next"]
      assert next =~ "mix juggernaut.survivors --run #{run.id} --page 2"

      ["mix", "juggernaut.survivors" | argv] = String.split(next)
      assert CLI.run(Mix.Tasks.Juggernaut.Survivors, argv, ctx) == 0
      assert [json] = infos()
      second = Jason.decode!(json)
      assert second["page"]["page"] == 2 and second["page"]["next"] == nil
      assert [%{"survivors" => [%{"status" => "no_coverage"}]}] = second["groups"]

      assert CLI.run(Mix.Tasks.Juggernaut.Survivors, ~w(--run latest~3), ctx) == 2
      assert [_message] = errors()
    end

    test "check scores a timeout kill as the gate does", %{ctx: _ctx} do
      run = Fixtures.run()
      timeout = Enum.find(run.mutants, &(&1.id == "Grant.check/2:boolean:91aa0e2"))
      checked = %{mutants: [timeout], results: run.results}

      assert Check.exit_code(checked) == 0
      assert Check.exit_code(checked, :killed) == 0
      assert Check.exit_code(checked, :survived) == 1

      harness = %{run.results | timeout.id => %{run.results[timeout.id] | status: :harness_error}}
      assert Check.exit_code(%{checked | results: harness}, :survived) == 3
    end

    test "survivors scores timeouts as the run was scored, else as configured now",
         %{ctx: ctx} do
      alias Juggernaut.CLI.Inputs, as: Survivors
      {:ok, config} = Juggernaut.Config.load(ctx.root, ctx.env)
      run = Fixtures.run()
      assert config.timeouts == :killed

      survived = %{run | summary: %{run.summary | timeouts: :survived}}
      assert Survivors.timeouts(survived, config) == :survived

      assert Survivors.timeouts(%{run | summary: %{run.summary | timeouts: nil}}, config) ==
               :killed

      assert Survivors.timeouts(%{run | summary: nil}, config) == :killed
    end

    test "check says a timeout kill counts as a survivor when the gate counts it so",
         %{ctx: _ctx} do
      run = Fixtures.run()
      timeout = Enum.find(run.mutants, &(&1.id == "Grant.check/2:boolean:91aa0e2"))
      checked = %{mutants: [timeout], results: run.results}

      [line, "exit 1"] = :human |> Check.report(checked, :survived) |> String.split("\n")
      assert line =~ "killed (timeout)"
      assert line =~ "counts as a survivor (timeouts: :survived)"

      [line, "exit 0"] = :human |> Check.report(checked, :killed) |> String.split("\n")
      refute line =~ "survivor"

      text = Check.report(:agent, checked, :survived)
      assert String.starts_with?(text, ~s({"format":1,"kind":"check","exit_code":1,))
      document = Jason.decode!(text)
      assert document["exit_code"] == 1

      assert [%{"status" => "killed", "kill_kind" => "timeout", "survivor" => true}] =
               document["mutants"]

      document = Jason.decode!(Check.report(:agent, checked, :killed))
      assert document["exit_code"] == 0
      assert [%{"survivor" => false}] = document["mutants"]
    end

    for {status, origin, code, line} <- [
          {:survived, nil, 1, "survived, 0 tests ran (why)"},
          {:no_coverage, nil, 1, "no_coverage, 0 tests ran (why)"},
          {:ignored, nil, 0, "ignored, 0 tests ran (why)"},
          {:equivalent, nil, 0, "equivalent, 0 tests ran (why)"},
          {:compile_error, nil, 0,
           "compile_error: not killed and not tested, because it does not compile; " <>
             "the gate does not score it (why)"},
          {:unproven, :build, 1, "unproven (build): not decided, so the check fails (why)"},
          {:unproven, :signal, 1, "unproven (signal): not decided, so the check fails (why)"},
          {:unproven, :timeout, 1, "unproven (timeout): not decided, so the check fails (why)"},
          {:pending, nil, 1, "pending: not decided, so the check fails (why)"},
          {:harness_error, nil, 3, "harness_error, 0 tests ran (why)"}
        ] do
      test "check of a mutant left #{status} #{origin} exits #{code} and says why",
           %{ctx: _ctx} do
        run = Fixtures.run()
        killed = Enum.find(run.mutants, &(run.results[&1.id].status == :killed))
        mutant = Enum.find(run.mutants, &(&1.id != killed.id))

        result = %Juggernaut.Result{
          mutant_id: mutant.id,
          status: unquote(status),
          origin: unquote(origin),
          reason: "why"
        }

        results = Map.put(run.results, mutant.id, result)

        # A killed mutant beside it changes nothing.
        for mutants <- [[mutant], [killed, mutant]], timeouts <- [:killed, :survived] do
          checked = %{mutants: mutants, results: results}
          assert Check.exit_code(checked, timeouts) == unquote(code)

          lines = :human |> Check.report(checked, timeouts) |> String.split("\n")
          assert "#{mutant.id}: #{unquote(line)}" in lines
          assert List.last(lines) == "exit #{unquote(code)}"

          document = Jason.decode!(Check.report(:agent, checked, timeouts))
          assert document["exit_code"] == unquote(code)

          assert %{"reason" => "why", "survivor" => survivor} =
                   Enum.find(document["mutants"], &(&1["status"] == unquote("#{status}")))

          assert survivor == unquote(status in [:survived, :no_coverage])
        end
      end
    end

    test "check of a mutant with no reason says only that it was not decided", %{ctx: _ctx} do
      [mutant | _] = Fixtures.run().mutants
      result = %Juggernaut.Result{mutant_id: mutant.id, status: :pending}
      checked = %{mutants: [mutant], results: %{mutant.id => result}}

      assert Check.report(:human, checked) ==
               "#{mutant.id}: pending: not decided, so the check fails\nexit 1"
    end

    test "check of a mutant that hit a harness error says its category and retry", %{ctx: _ctx} do
      run = Fixtures.harness_run()
      mutant = Enum.find(run.mutants, &(run.results[&1.id].status == :harness_error))
      checked = %{mutants: [mutant], results: run.results}

      document = Jason.decode!(Check.report(:agent, checked))
      assert document["exit_code"] == 3

      assert document["error"] == %{
               "category" => "control",
               "retry" => false,
               "message" => "1 mutant hit a harness error"
             }

      assert :human |> Check.report(checked) |> String.split("
") |> Enum.take(-2) == [
               "category: control; a retry will not help until the cause is fixed",
               "exit 3"
             ]

      killed = Enum.find(run.mutants, &(run.results[&1.id].status == :killed))
      document = Jason.decode!(Check.report(:agent, %{checked | mutants: [killed]}))
      assert Map.fetch!(document, "error") == nil
    end

    test "check --format json is the MTE report of the named mutants, with no newline",
         %{ctx: _ctx} do
      alias Juggernaut.View.MTE
      run = Fixtures.run()
      checked = %{mutants: run.mutants, results: run.results}
      text = Check.report(:json, checked, :survived)

      refute String.ends_with?(text, "\n")
      document = Jason.decode!(text)
      assert %{"lane" => "gate", "scope" => "files", "base" => nil} = document["config"]

      files = run.mutants |> Enum.map(& &1.file) |> Enum.uniq() |> Enum.sort()
      assert [_, _ | _] = files
      assert Map.keys(document["files"]) == files

      statuses =
        for {_file, %{"mutants" => mutants}} <- document["files"],
            mutant <- mutants,
            into: %{},
            do: {mutant["id"], mutant["status"]}

      assert statuses == Map.new(run.mutants, &{&1.id, MTE.status(run.results[&1.id])})
    end

    test "check names the test that killed a mutant, and only when one did", %{ctx: _ctx} do
      run = Fixtures.run()

      mutant =
        Enum.find(run.mutants, &match?(%{status: :killed, killed_by: %{}}, run.results[&1.id]))

      result = run.results[mutant.id]
      checked = %{mutants: [mutant], results: run.results}

      assert Check.report(:human, checked) ==
               "#{mutant.id}: killed (#{result.kill_kind}) by #{result.killed_by.id}\nexit 0"

      results = %{run.results | mutant.id => %{result | killed_by: nil}}

      assert Check.report(:human, %{checked | results: results}) ==
               "#{mutant.id}: killed (#{result.kill_kind})\nexit 0"
    end

    test "check's agent document puts survivor after the fields of each mutant", %{ctx: _ctx} do
      run = Fixtures.run()
      checked = %{mutants: Enum.take(run.mutants, 1), results: run.results}

      document = Jason.decode!(Check.report(:agent, checked), objects: :ordered_objects)
      [%Jason.OrderedObject{values: [{"id", _} | _] = values}] = document["mutants"]
      assert {"survivor", _} = List.last(values)
    end

    test "scope/2 reads the scope flags and positional files", %{ctx: _ctx} do
      alias Mix.Tasks.Juggernaut, as: Task
      scope = &{:ok, Map.merge(%{ref: nil, files: [], core: false}, &1)}
      assert Task.scope([], []) == scope.(%{kind: :changed})
      assert Task.scope([changed: true], []) == scope.(%{kind: :changed})
      assert Task.scope([since: "v1"], []) == scope.(%{kind: :since, ref: "v1"})
      assert Task.scope([full: true], []) == scope.(%{kind: :full})
      assert Task.scope([full: true, core: true], []) == scope.(%{kind: :full, core: true})

      assert Task.scope([files: ["a.ex"], core: true], ["b.ex"]) ==
               {:ok, %{kind: :files, ref: nil, files: ["a.ex", "b.ex"], core: true}}

      assert Task.scope([since: "v1", files: ["a.ex"]], ["b.ex"]) ==
               scope.(%{kind: :since, ref: "v1", files: ["a.ex", "b.ex"]})

      assert {:error, %{message: "files cannot be combined with --changed"}} =
               Task.scope([changed: true], ["b.ex"])
    end
  end

  describe "argument rules" do
    test "check needs at least one id; explain exactly one", %{ctx: ctx} do
      assert CLI.run(Check, [], ctx) == 2
      assert errors() == ["error: expected at least 1 argument, got 0"]
      assert CLI.run(Mix.Tasks.Juggernaut.Explain, ~w(a b), ctx) == 2
      assert errors() == ["error: expected 1 argument, got 2"]
    end

    test "compare needs two runs, or one with --mutare", %{ctx: ctx} do
      assert CLI.run(Mix.Tasks.Juggernaut.Compare, ~w(latest), ctx) == 2
      assert errors() == ["error: expected RUN_A RUN_B, got 1 runs"]
      assert CLI.run(Mix.Tasks.Juggernaut.Compare, ~w(a b --mutare r.json), ctx) == 2
      assert errors() == ["error: expected one RUN with --mutare, got 2"]
      assert CLI.run(Mix.Tasks.Juggernaut.Compare, ~w(latest --mutare r.json), ctx) == 2
      assert [message] = errors()
      assert message =~ ~r{\Aerror: cannot read .*/r.json: no such file}
    end

    test "profile checks its RUN argument", %{ctx: ctx} do
      assert CLI.run(Mix.Tasks.Juggernaut.Profile, ~w(yesterday), ctx) == 2
      assert [message] = errors()
      assert message =~ "invalid RUN: expected latest, latest~N or a run id"
      assert Profile.run_ref(["latest~2"]) == {:ok, {:latest, 2}}
      assert Profile.run_ref([]) == {:ok, {:latest, 0}}
    end

    test "survivors and report validate their enums and run references", %{ctx: ctx} do
      assert CLI.run(Mix.Tasks.Juggernaut.Survivors, ~w(--group-by colour), ctx) == 2
      assert [message] = errors()
      assert message =~ "--group-by: expected one of module, file, operator"
      assert CLI.run(Mix.Tasks.Juggernaut.Report, ~w(--run nope), ctx) == 2
      assert [message] = errors()
      assert message =~ "--run"
    end

    test "server flags are exclusive and its idle timeout is a duration", %{ctx: ctx} do
      assert CLI.run(Mix.Tasks.Juggernaut.Server, ~w(--stop --status), ctx) == 2
      assert errors() == ["error: --stop and --status cannot be combined"]
      assert CLI.run(Mix.Tasks.Juggernaut.Server, ~w(--idle-timeout forever), ctx) == 2
      assert [message] = errors()
      assert message =~ "--idle-timeout"
    end

    test "the watch sends the inner lane unless a lane is named, without --watch", %{ctx: _ctx} do
      alias Mix.Tasks.Juggernaut, as: Task
      assert Task.watch_argv(~w(--watch --format agent)) == ~w(--lane inner --format agent)
      assert Task.watch_argv(~w(--lane gate --watch)) == ~w(--lane gate)
    end

    test "a server's status reads as one line", %{ctx: ctx} do
      alias Mix.Tasks.Juggernaut.Server

      status = %{
        "port" => 4001,
        "os_pid" => "12",
        "pool" => nil,
        "running" => nil,
        "queued" => 0,
        "jobs" => 0
      }

      assert Server.status_text(status) =~ "127.0.0.1:4001 (os pid 12): pool not booted yet"

      busy = %{
        status
        | "pool" => %{"workers" => 2},
          "running" => "--full",
          "queued" => 1,
          "jobs" => 3
      }

      assert Server.status_text(busy) ==
               "Server on 127.0.0.1:4001 (os pid 12): pool of 2 workers, running: mix juggernaut --full, 1 queued, 3 jobs done"

      # HOL-320: an index the server moved aside as it started, while it holds it.
      old = "/p/_build/juggernaut-old-20261207T080000Z/coverage/index.etf"

      assert Server.status_text(Map.put(busy, "index_moved_aside", old)) ==
               Server.status_text(busy) <> "; coverage index moved aside to #{old}"

      assert CLI.run(Server, ["--status"], ctx) == 0
      assert infos() == ["No server is running for this checkout."]
      assert CLI.run(Server, ["--stop"], ctx) == 0
      assert infos() == ["No server is running for this checkout."]
    end

    test "triage needs exactly one well-formed action", %{ctx: _ctx} do
      alias Mix.Tasks.Juggernaut.Triage

      assert Triage.action([equivalent: true, reason: " same "], ["abcd"]) ==
               {:ok, {:equivalent, "abcd", "same"}}

      assert Triage.action([revoke: "abcd"], []) == {:ok, {:revoke, "abcd"}}
      assert Triage.action([ack: "abcd", as: "holsee"], []) == {:ok, {:ack, "abcd", "holsee"}}
      assert Triage.action([list: true], []) == {:ok, :list}

      assert {:error, %{message: "--reason is required and must not be empty"}} =
               Triage.action([equivalent: true, reason: "  "], ["abcd"])

      assert {:error, %{message: "--reason is required and must not be empty"}} =
               Triage.action([equivalent: true], ["abcd"])

      assert {:error, %{message: "say what the claim is: ID --equivalent --reason TEXT"}} =
               Triage.action([reason: "x"], ["abcd"])

      assert {:error, %{message: "--equivalent needs a mutant ID"}} =
               Triage.action([equivalent: true, reason: "x"], [])

      assert {:error, %{message: "--ack needs --as NAME"}} = Triage.action([ack: "abcd"], [])
      assert {:error, %{message: "nothing to do: " <> _}} = Triage.action([], [])

      assert {:error, %{message: "give only one of " <> _}} =
               Triage.action([list: true, revoke: "a"], [])
    end
  end
end
