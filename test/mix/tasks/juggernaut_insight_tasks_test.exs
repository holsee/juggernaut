defmodule Mix.Tasks.JuggernautInsightTasksTest do
  # Mix.shell/1 is global, so these tests run serially.
  use Juggernaut.UnitCase, async: false

  alias Juggernaut.CLI
  alias Juggernaut.Fixtures
  alias Juggernaut.Store
  alias Juggernaut.Store.History
  alias Juggernaut.Store.Layout
  alias Juggernaut.Store.Lock
  alias Juggernaut.Store.Runs
  alias Mix.Tasks.Juggernaut, as: Tasks

  @moduletag :tmp

  # A project with two recorded runs (the fixture run, then a later one), their history,
  # the mutated sources and the test files.
  setup %{tmp_dir: dir} do
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(Mix.Shell.IO) end)

    for {file, text} <- Fixtures.sources(), do: write(dir, file, text)
    for file <- Fixtures.test_files(), do: write(dir, file, "")

    root = Store.root(dir)
    {:ok, :created} = Layout.ensure(root)

    for run <- [Fixtures.run(), Fixtures.later_run()] do
      :ok = Runs.write(root, run)
      :ok = History.append(root, run)
    end

    %{ctx: %{env: %{}, root: dir}}
  end

  defp write(dir, file, text) do
    path = Path.join(dir, file)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, text)
  end

  defp output do
    receive do
      {:mix_shell, :info, [message]} -> message
    after
      0 -> flunk("nothing printed on stdout")
    end
  end

  defp error do
    receive do
      {:mix_shell, :error, [message]} -> message
    after
      0 -> flunk("nothing printed on stderr")
    end
  end

  describe "after a run that was killed (HOL-608)" do
    @shown "20261124T090000Z-0b0b"
    @killed "20261125T090000Z-dead"
    @warning "warning: the latest run, #{@killed} (started 2026-11-25T09:00:00Z), was stopped or " <>
               "crashed before its end and left no result; used here is run #{@shown}, from before it"

    setup %{ctx: ctx} do
      root = Store.root(ctx.root)
      mark = Jason.encode!(%{"format" => 1, "lock" => @killed, "ended" => false})
      File.write!(Layout.started_file(root, @killed), mark)
      :ok
    end

    for {task, argv} <- [
          {Tasks.Survivors, []},
          {Tasks.Explain, ["4be1"]},
          {Tasks.Report, []},
          {Tasks.Profile, []},
          {Tasks.Advise, []}
        ] do
      test "#{inspect(task)} says on stderr that it shows the run before it", %{ctx: ctx} do
        assert CLI.run(unquote(task), unquote(argv), ctx) == 0
        assert error() == @warning
        refute output() =~ @killed
        refute_received {:mix_shell, :error, _more}
      end
    end

    # HOL-608 review: two sides that each mean a latest run warn once, naming the newer.
    test "compare says it once, of the run the latest side used", %{ctx: ctx} do
      assert CLI.run(Tasks.Compare, ~w(latest~1 latest), ctx) == 0
      assert error() == @warning
      refute_received {:mix_shell, :error, _more}

      assert CLI.run(Tasks.Compare, ~w(#{@shown} latest~1), ctx) == 0
      assert error() =~ "used here is run 20261123T150102Z-7f3a, from before it"
      refute_received {:mix_shell, :error, _more}
    end

    test "the agent documents hold it, and stdout only the document", %{ctx: ctx} do
      for {task, argv} <- [{Tasks.Survivors, []}, {Tasks.Explain, ["4be1"]}] do
        assert CLI.run(task, argv ++ ~w(--format agent), ctx) == 0

        assert %{"run_id" => @shown, "unfinished_run" => unfinished} = Jason.decode!(output())

        assert unfinished ==
                 %{
                   "run_id" => @killed,
                   "started_at" => "2026-11-25T09:00:00Z",
                   "state" => "stopped"
                 }

        assert error() == @warning
      end
    end

    test "what goes to a pull request says it", %{ctx: ctx} do
      assert CLI.run(Tasks.Survivors, ~w(--format markdown), ctx) == 0
      assert output() =~ "\n**Warning:** the latest run, #{@killed} "

      assert CLI.run(Tasks.Survivors, ~w(--format github), ctx) == 0
      assert output() =~ ~r/\A::warning title=Juggernaut::the latest run, #{@killed} /
    end

    test "the page of the report says it above its tabs", %{ctx: ctx} do
      assert CLI.run(Tasks.Report, [], ctx) == 0
      page = File.read!(output())
      assert page =~ ~s(<p class="unfinished" role="note">The latest run, #{@killed} )
      assert page =~ "from before it.</p>\n<main"
    end

    test "a run named by its id is shown without a word", %{ctx: ctx} do
      assert CLI.run(Tasks.Survivors, ~w(--format agent --run #{@shown}), ctx) == 0
      refute Map.has_key?(Jason.decode!(output()), "unfinished_run")
      refute_received {:mix_shell, :error, _line}

      assert CLI.run(Tasks.Survivors, ~w(--run latest~1), ctx) == 0
      assert error() =~ "used here is run 20261123T150102Z-7f3a, from before it"
    end

    test "with no run before it the error comes after the warning", %{ctx: ctx} do
      File.rm_rf!(Path.dirname(Layout.run_file(Store.root(ctx.root), @shown)))
      File.rm_rf!(Path.dirname(Layout.run_file(Store.root(ctx.root), Fixtures.run().id)))

      assert CLI.run(Tasks.Explain, ["4be1"], ctx) == 2
      assert error() =~ "left no result; no run recorded before it can be used here"
      assert error() == "error: no runs recorded yet"
    end

    test "a run that may go on is said to", %{ctx: ctx} do
      {:ok, lock} = Lock.acquire(Store.root(ctx.root), @killed)
      assert CLI.run(Tasks.Survivors, ~w(--format agent), ctx) == 0
      assert %{"unfinished_run" => %{"state" => "unknown"}} = Jason.decode!(output())
      assert error() =~ "has left no result: it is still running, or it was stopped a moment ago"
      Lock.release(lock)
    end
  end

  test "without such a run nothing is said, and no document has the key", %{ctx: ctx} do
    assert CLI.run(Tasks.Survivors, ~w(--format agent), ctx) == 0
    refute Map.has_key?(Jason.decode!(output()), "unfinished_run")
    assert CLI.run(Tasks.Report, [], ctx) == 0
    refute File.read!(output()) =~ ~s(<p class="unfinished")
    refute_received {:mix_shell, :error, _line}
  end

  describe "explain" do
    test "shows a mutant of the latest run, or of an earlier one", %{ctx: ctx} do
      assert CLI.run(Tasks.Explain, ["4be1"], ctx) == 0

      assert output() =~
               "Grant.check/2:relational:4be1c09  SURVIVED  core  (run 20261124T090000Z-0b0b)"

      assert CLI.run(Tasks.Explain, ~w(4be1c09 --run latest~1), ctx) == 0
      text = output()
      assert text =~ "killed by  test/demo/grant_test.exs:12"
      assert text =~ "  >   41 |     a > b and\n"
    end

    test "agent format, and an unknown id is exit 2", %{ctx: ctx} do
      assert CLI.run(Tasks.Explain, ~w(0a91c3e --format agent --run 20261123T150102Z-7f3a), ctx) ==
               0

      doc = Jason.decode!(output())
      assert doc["mutant"]["suggested_test_file"] == "test/demo/client_test.exs"
      assert doc["mutant"]["excerpt"]["start_line"] == 104

      assert CLI.run(Tasks.Explain, ["beef"], ctx) == 2
      assert error() == "error: unknown mutant beef in run 20261124T090000Z-0b0b"
    end
  end

  describe "survivors" do
    test "groups and pages the latest run's survivors", %{ctx: ctx} do
      assert CLI.run(Tasks.Survivors, ~w(--group-by operator --per-page 1), ctx) == 0
      text = output()

      assert text =~
               "Survivors of run 20261124T090000Z-0b0b: 2 survived, 1 not covered, by operator"

      assert text =~ "relational  core  (1 survivor)"

      assert text =~
               "2 more, see --page 2 (mix juggernaut.survivors --run 20261124T090000Z-0b0b --page 2 --per-page 1 --group-by operator)"
    end

    test "core only, in the agent format; an invalid config is exit 2", %{ctx: ctx} do
      assert CLI.run(Tasks.Survivors, ~w(--core-only --format agent), ctx) == 0
      doc = Jason.decode!(output())
      assert [%{"key" => "lib/demo/grant.ex", "core" => true, "total" => 1}] = doc["groups"]

      write(ctx.root, ".juggernaut.exs", "[workers: 0]")
      assert CLI.run(Tasks.Survivors, [], ctx) == 2
      assert error() =~ "error: .juggernaut.exs: "
    end
  end

  describe "history" do
    test "lists recorded runs and checks --since", %{ctx: ctx} do
      assert CLI.run(Tasks.History, [], ctx) == 0
      text = output()
      assert text =~ "Runs (2 of 2, newest first"
      assert text =~ "Trends, oldest to newest (2 runs)"

      assert CLI.run(Tasks.History, ~w(--format json --since 2026-11-24), ctx) == 0

      assert %{"shown" => 1, "runs" => [%{"run_id" => "20261124T090000Z-0b0b"}]} =
               Jason.decode!(output())

      assert CLI.run(Tasks.History, ~w(--since yesterday), ctx) == 2
      assert error() == "error: invalid value for --since: expected YYYY-MM-DD, got: yesterday"
    end
  end

  describe "profile" do
    test "profiles a run, and an unknown run is exit 2", %{ctx: ctx} do
      assert CLI.run(Tasks.Profile, ["latest~1"], ctx) == 0
      assert output() =~ "Profile of run 20261123T150102Z-7f3a: wall 41.2 s (measured)"

      assert CLI.run(Tasks.Profile, ~w(--format json), ctx) == 0
      assert Jason.decode!(output())["run_id"] == "20261124T090000Z-0b0b"

      assert CLI.run(Tasks.Profile, ["latest~5"], ctx) == 2
      assert error() == "error: no run latest~5: fewer than 6 runs recorded"
    end
  end

  describe "compare" do
    test "two runs: the blocking class first", %{ctx: ctx} do
      assert CLI.run(Tasks.Compare, ~w(latest~1 latest), ctx) == 0

      assert output() =~
               "BLOCKING: killed in A, not killed in B, on core (1)\n  Grant.check/2:relational:4be1c09"
    end

    test "a Mutare report against a run, and a report with Pending refused", %{ctx: ctx} do
      File.cp!("test/fixtures/mte/notbot-mutare.json", Path.join(ctx.root, "mutation.json"))
      assert CLI.run(Tasks.Compare, ~w(latest --mutare mutation.json --format json), ctx) == 0
      doc = Jason.decode!(output())
      assert doc["a"]["label"] == "mutation.json"
      assert doc["a"]["score"] == %{"stryker" => 99.0, "mutare" => 99.5}
      assert doc["pairing"] == "location"

      report = Jason.decode!(File.read!("test/fixtures/mte/notbot-mutare.json"))

      report =
        update_in(report, ["files", "lib/notbot/brain/reviews.ex", "mutants"], fn [m | rest] ->
          [%{m | "status" => "Pending"} | rest]
        end)

      write(ctx.root, "partial.json", Jason.encode!(report))

      assert CLI.run(Tasks.Compare, ~w(latest --mutare partial.json), ctx) == 2
      assert error() =~ "has 1 Pending mutants"

      assert CLI.run(
               Tasks.Compare,
               ~w(latest --mutare partial.json --allow-pending --format markdown),
               ctx
             ) == 0

      assert output() =~ "## Juggernaut comparison"
    end

    test "scores timeouts as the configuration says, and refuses an invalid one", %{ctx: ctx} do
      write(ctx.root, ".juggernaut.exs", "[timeouts: :survived]")
      assert CLI.run(Tasks.Compare, ~w(latest~1 latest --format json), ctx) == 0
      doc = Jason.decode!(output())
      assert doc["timeouts"] == "survived"
      assert doc["a"]["score"]["stryker"] == 25.0

      write(ctx.root, ".juggernaut.exs", "[workers: 0]")
      assert CLI.run(Tasks.Compare, ~w(latest~1 latest), ctx) == 2
      assert error() =~ "error: .juggernaut.exs: "
    end

    test "an invalid run reference is exit 2", %{ctx: ctx} do
      assert CLI.run(Tasks.Compare, ~w(latest yesterday), ctx) == 2
      assert error() =~ "invalid RUN: expected latest, latest~N or a run id"
    end
  end

  describe "report" do
    test "writes the dashboard and prints its path", %{ctx: ctx} do
      assert CLI.run(Tasks.Report, [], ctx) == 0
      path = output()
      assert path == Path.join(ctx.root, "_build/juggernaut/report/index.html")
      html = File.read!(path)
      assert html =~ ~s(<section id="inspector")
      refute html =~ "https://"

      assert CLI.run(Tasks.Report, ~w(--run latest~1 --output site/jg.html --limit 1), ctx) == 0
      assert output() == Path.join(ctx.root, "site/jg.html")
    end

    test "an unknown run or an invalid configuration is exit 2", %{ctx: ctx} do
      assert CLI.run(Tasks.Report, ~w(--run latest~5), ctx) == 2
      assert error() =~ "error: "

      write(ctx.root, ".juggernaut.exs", "[workers: 0]")
      assert CLI.run(Tasks.Report, [], ctx) == 2
      assert error() =~ "error: .juggernaut.exs: "
    end
  end
end
