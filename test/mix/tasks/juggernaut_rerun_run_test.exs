defmodule Mix.Tasks.JuggernautRerunRunTest do
  @moduledoc """
  A `--changed` gate says the same however often it is run on a commit, and whatever ran
  before it (HOL-461): a run probes the changed test and records what the weakened test
  covers, and the next run still follows what the test covered before. End to end on a
  copy of `test/fixtures/plain_lib`, whose `test/flow_test.exs` covers `other.ex` and
  `step.ex` and has the name of neither. Each case starts on a branch of its own with the
  whole coverage index that `--full --max-mutants 1` wrote on `main`.
  """
  # Mix.shell/1 is global, so these tests run serially.
  use Juggernaut.IntegrationCase, async: false

  @moduletag :e2e

  alias Juggernaut.CLI
  alias Juggernaut.Coverage.Index
  alias Juggernaut.FixtureProject
  alias Juggernaut.PoolHelpers
  alias Juggernaut.Server
  alias Juggernaut.Store
  alias Juggernaut.Store.Layout
  alias Mix.Tasks.Juggernaut, as: RunTask
  alias Mix.Tasks.Juggernaut.Check
  alias Mix.Tasks.Juggernaut.Server, as: ServerTask

  @moduletag timeout: 900_000
  @moduletag capture_log: true

  @core "lib/plain_lib/core.ex"
  @other "lib/plain_lib/other.ex"
  @step "lib/plain_lib/step.ex"
  @slow "lib/plain_lib/slow.ex"
  @slow_test "test/plain_lib/slow_test.exs"
  @flow_test "test/flow_test.exs"
  @core_test "test/plain_lib/core_test.exs"
  @support "test/support/numbers.exs"

  @files %{
    @other => """
    defmodule PlainLib.Other do
      def twice(x), do: double(x)
      def double(x), do: x * 2
    end
    """,
    @step => """
    defmodule PlainLib.Step do
      def inc(x), do: x + 1
    end
    """,
    @flow_test => """
    defmodule PlainLib.FlowTest do
      use ExUnit.Case, async: true

      test "twice", do: assert(PlainLib.Other.twice(3) == 6)
      test "inc", do: assert(PlainLib.Step.inc(3) == 4)
    end
    """,
    @slow => """
    defmodule PlainLib.Slow do
      def base, do: 7
    end
    """,
    # One of its tests is excluded, so no run ever probes it.
    @slow_test => """
    defmodule PlainLib.SlowTest do
      use ExUnit.Case, async: true

      test "base", do: assert(PlainLib.Slow.base() == 7)

      @tag :slow
      test "twice", do: assert(PlainLib.Other.twice(2) == 4)
    end
    """,
    "test/test_helper.exs" => "ExUnit.start(exclude: [:slow])\n",
    @support => "# Numbers the tests use.\n",
    ".juggernaut.exs" => """
    [
      core: ["lib/plain_lib/core.ex", "lib/plain_lib/other.ex"],
      raw_calls: [{PlainLib.Query, :where}]
    ]
    """
  }

  setup_all do
    root = FixtureProject.copy!("plain_lib", "rerun_plain_lib", git: true)
    cover = PoolHelpers.cover_root!("rerun_plain_lib")
    Mix.shell(Mix.Shell.Process)

    on_exit(fn ->
      Mix.shell(Mix.Shell.IO)
      PoolHelpers.import_cover(cover)
    end)

    for {file, content} <- @files, do: write!(root, file, content)
    commit!(root, "flow")

    ctx = %{
      env: %{},
      root: root,
      deps_path: Mix.Project.deps_path(),
      worker_opts: PoolHelpers.cover_opts(cover),
      progress: fn _line -> :ok end
    }

    # An index of some files only, as a release run on the core leaves.
    %{code: 0} = gate(ctx, ["--files", @step])
    part = root |> index_file() |> File.read!()
    # The cheap way to a whole one, over it: the probe comes before the limit applies.
    built = gate(ctx, ["--full", "--max-mutants", "1"])
    index = root |> index_file() |> File.read!()
    %{ctx: ctx, root: root, part: part, built: built, index: index}
  end

  # Every case starts on a fresh branch of main, with the index main's run wrote.
  setup %{root: root, index: index} do
    git!(root, ["checkout", "-q", "-f", "main"])
    git!(root, ["clean", "-fdq"])
    git!(root, ["branch", "-q", "-f", "feature", "main"])
    git!(root, ["checkout", "-q", "feature"])
    File.write!(index_file(root), index)
    on_exit(fn -> drain(:info) ++ drain(:error) end)
    :ok
  end

  defp index_file(root), do: root |> Store.root() |> Layout.coverage_index_file()

  defp git!(root, args), do: FixtureProject.git!(root, args)

  defp commit!(root, message) do
    git!(root, ["add", "-A"])
    git!(root, ["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", message])
  end

  defp write!(root, file, content) do
    path = Path.join(root, file)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
  end

  defp edit!(root, file, from, to) do
    content = File.read!(Path.join(root, file))
    true = String.contains?(content, from)
    write!(root, file, String.replace(content, from, to, global: false))
  end

  # The flow test no longer runs `Other.twice/1`.
  defp weaken!(root, file \\ @flow_test),
    do: edit!(root, file, "PlainLib.Other.twice(3) == 6", "1 + 1 == 2")

  defp gate(ctx, argv \\ []) do
    code = CLI.run(RunTask, argv ++ ~w(--workers 2 --format agent --seed 7 --no-cache), ctx)
    documents = Enum.map(drain(:info), &Jason.decode!/1)
    said(code, List.first(documents), drain(:error))
  end

  # What a repeated gate must say again.
  defp said(code, %{"summary" => summary} = document, _errors) do
    %{
      code: code,
      scope: summary["scope"],
      mutants: summary["counts"]["mutants"],
      failures: summary["failures"],
      survivors: document["survivors"] |> Enum.map(& &1["id"]) |> Enum.sort(),
      files: document["survivors"] |> Enum.map(& &1["file"]) |> Enum.uniq() |> Enum.sort()
    }
  end

  defp said(code, document, errors), do: %{code: code, document: document, errors: errors}

  defp drain(kind) do
    receive do
      {:mix_shell, ^kind, [message]} -> [message | drain(kind)]
    after
      0 -> []
    end
  end

  # Runs the gate three times: each says what the first said, which is returned.
  defp gate_thrice(ctx, argv \\ []) do
    first = gate(ctx, argv)
    assert gate(ctx, argv) == first
    assert gate(ctx, argv) == first
    first
  end

  defp assert_caught(run) do
    assert run.code == 1
    assert @other in run.files
    assert Enum.any?(run.failures, &(&1["rule"] == "core" and &1["file"] == @other))
  end

  test "a full run of one mutant builds a whole index", %{built: built, root: root} do
    assert built.code == 1
    assert "incomplete" in Enum.map(built.failures, & &1["rule"])

    seen = (root |> index_file() |> Index.read()).seen
    flow = seen[@flow_test]
    assert Enum.sort(Map.keys(flow.covered)) == [@other, @step]
    {slow, others} = Map.pop!(seen, @slow_test)
    assert Map.values(slow.whole) == [:some_tests]
    assert map_size(others) == 3

    assert Enum.all?(others, fn {_test, %{whole: whole}} -> Map.values(whole) == [:every_test] end)
  end

  test "a changed test with an excluded one is told of, never refused", %{ctx: ctx, root: root} do
    edit!(root, @slow_test, "PlainLib.Slow.base() == 7", "is_integer(PlainLib.Slow.base())")
    commit!(root, "weaken")

    run = gate_thrice(ctx, ["--require-index"])
    assert run.code == 1
    assert run.files == [@slow]
    assert run.scope["followed_by_name"] == [%{"test" => @slow_test, "sources" => [@slow]}]
  end

  test "an index of some files knows no test: it is told of, and refused under --require-index",
       %{ctx: ctx, root: root, part: part} do
    File.write!(index_file(root), part)
    weaken!(root)
    commit!(root, "weaken")

    refused = gate_thrice(ctx, ["--require-index"])
    assert refused.code == 2
    assert inspect(refused) =~ "mix juggernaut --full --max-mutants 1"

    run = gate_thrice(ctx)
    assert run.scope["followed_by_name"] == [%{"test" => @flow_test, "sources" => []}]
  end

  test "a weakened test fails every gate, with --require-index too", %{ctx: ctx, root: root} do
    weaken!(root)
    commit!(root, "weaken")

    run = gate_thrice(ctx)
    assert_caught(run)
    assert run.scope["followed_by_name"] == []
    assert gate(ctx, ["--require-index"]) == run
  end

  test "a deleted test fails every gate, with --require-index too", %{ctx: ctx, root: root} do
    File.rm!(Path.join(root, @flow_test))
    commit!(root, "delete")

    run = gate_thrice(ctx)
    assert_caught(run)
    assert @step in run.files
    assert gate(ctx, ["--require-index"]) == run
  end

  test "a renamed and weakened test fails every gate, with --require-index too",
       %{ctx: ctx, root: root} do
    git!(root, ["mv", @flow_test, "test/stream_test.exs"])
    weaken!(root, "test/stream_test.exs")
    commit!(root, "rename")

    run = gate_thrice(ctx)
    assert_caught(run)
    assert run.scope["followed_by_name"] == []
    assert gate(ctx, ["--require-index"]) == run
  end

  test "a test weakened in two commits, each gated, fails every gate", %{ctx: ctx, root: root} do
    weaken!(root)
    commit!(root, "weaken")
    first = gate(ctx)
    assert_caught(first)
    assert first.files == [@other]

    edit!(root, @flow_test, "PlainLib.Step.inc(3) == 4", "2 + 2 == 4")
    commit!(root, "weaken again")
    run = gate_thrice(ctx, ["--require-index"])
    assert_caught(run)
    assert run.files == [@other, @step]
  end

  test "a test weakened with a test-support change fails every gate", %{ctx: ctx, root: root} do
    weaken!(root)
    edit!(root, @flow_test, "PlainLib.Step.inc(3) == 4", "2 + 2 == 4")
    write!(root, @support, "# Other numbers.\n")
    commit!(root, "weaken with support")

    run = gate_thrice(ctx, ["--require-index"])
    assert_caught(run)
    # `step.ex` is not core, so only what the test covered at the base brings it in.
    assert @step in run.files
    assert run.scope["widened"]["by"] == [@support]
  end

  test "an index first built on the branch is told of, and refused under --require-index",
       %{ctx: ctx, root: root} do
    File.rm!(index_file(root))
    edit!(root, @core_test, "    assert Core.sign(3) == :positive\n", "")
    commit!(root, "weaken")

    run = gate_thrice(ctx)
    assert run.code == 1
    assert run.files == [@core]
    assert run.scope["followed_by_name"] == [%{"test" => @core_test, "sources" => [@core]}]

    refused = gate_thrice(ctx, ["--require-index"])
    assert refused.code == 2
    assert inspect(refused) =~ "does not know the changed test files #{@core_test}"
  end

  test "once the base holds the change the gate passes, and still says the same each time",
       %{ctx: ctx, root: root} do
    weaken!(root)
    commit!(root, "weaken")
    assert_caught(gate(ctx))

    # Merged: the next branch starts from the weakened test.
    git!(root, ["branch", "-q", "-f", "merged"])
    ctx = %{ctx | env: %{"JUGGERNAUT_BASE" => "merged"}}
    edit!(root, @step, "x + 1", "1 + x")
    commit!(root, "edit step")
    run = gate_thrice(ctx, ["--require-index"])
    assert run.code == 0
    assert run.mutants > 0

    # What the test covered long ago is still followed when it changes again.
    edit!(root, @flow_test, "1 + 1 == 2", "2 + 1 == 3")
    commit!(root, "edit the test")
    run = gate_thrice(ctx)
    assert_caught(run)
    # A whole run probed another content than the base's, so it is told of.
    assert [%{"test" => @flow_test}] = run.scope["followed_by_name"]
  end

  test "an advisory inner run first does not turn the gate green", %{ctx: ctx, root: root} do
    weaken!(root)
    # The inner lane probes only for the clauses that changed.
    edit!(root, @step, "x + 1", "1 + x")
    commit!(root, "weaken")

    assert gate(ctx, ["--lane", "inner"]).mutants > 0
    assert_caught(gate_thrice(ctx, ["--require-index"]))
  end

  # The final reviewer's first sequence: a run whose base already holds the weakening.
  test "an inner run since HEAD after the commit does not turn the gate green",
       %{ctx: ctx, root: root} do
    weaken!(root)
    commit!(root, "weaken")
    edit!(root, @step, "x + 1", "1 + x")
    assert gate(ctx, ["--lane", "inner", "--since", "HEAD"]).mutants > 0
    edit!(root, @step, "1 + x", "x + 1")

    assert_caught(gate_thrice(ctx, ["--require-index"]))
  end

  # The second: the source stopped calling what the test covers, for one gate.
  test "coverage lost to a source edit that is undone is still followed",
       %{ctx: ctx, root: root} do
    edit!(root, @other, "do: double(x)", "do: x + x")
    assert gate(ctx).mutants > 0
    git!(root, ["checkout", "-q", "--", "."])

    weaken!(root)
    commit!(root, "weaken")
    run = gate_thrice(ctx, ["--require-index"])
    assert_caught(run)
    assert Enum.any?(run.survivors, &(&1 =~ "Other.double/1"))
  end

  test "a check of a mutant first does not turn the gate green", %{ctx: ctx, root: root} do
    # A check looks its mutants up in the latest run.
    assert gate(ctx, ["--files", @other]).code == 0
    weaken!(root)
    commit!(root, "weaken")

    argv = [mutant_id(root) | ~w(--no-server --format agent --seed 7)]
    assert CLI.run(Check, argv, ctx) == 1
    assert [_checked] = drain(:info)
    assert_caught(gate_thrice(ctx, ["--require-index"]))
  end

  test "a run its baseline stopped does not turn the gate green", %{ctx: ctx, root: root} do
    weaken!(root)
    commit!(root, "weaken")

    failing = "\n  test \"broken\", do: assert(PlainLib.Other.twice(1) == 3)\nend\n"
    edit!(root, @flow_test, "\nend\n", failing)
    assert gate(ctx).code == 3

    edit!(root, @flow_test, failing, "\nend\n")
    assert_caught(gate_thrice(ctx, ["--require-index"]))
  end

  test "a probe for another file's mutants keeps what the test covered",
       %{ctx: ctx, root: root, index: index} do
    edit!(root, @step, "x + 1", "1 + x")
    commit!(root, "edit step")
    assert gate(ctx).code == 0

    weaken!(root)
    commit!(root, "weaken")
    run = gate_thrice(ctx, ["--require-index"])
    assert_caught(run)

    # As when both commits are gated once, from main's index.
    File.write!(index_file(root), index)
    assert gate(ctx) == run
  end

  test "another branch gated in between loses nothing", %{ctx: ctx, root: root} do
    weaken!(root)
    commit!(root, "weaken")
    first = gate(ctx)
    assert_caught(first)

    git!(root, ["checkout", "-q", "-B", "second", "main"])
    edit!(root, @step, "x + 1", "1 + x")
    commit!(root, "edit step")
    assert gate(ctx).code == 0

    git!(root, ["checkout", "-q", "feature"])
    assert gate_thrice(ctx, ["--require-index"]) == first
  end

  test "gates answered by a warm server say the same", %{ctx: ctx, root: root} do
    weaken!(root)
    commit!(root, "weaken")
    alone = gate(ctx, ["--no-server"])
    assert_caught(alone)

    {:ok, server} = Server.start(ServerTask.server_opts([idle_timeout: 0, workers: 2], ctx))
    on_exit(fn -> Server.stop(server) end)
    assert gate_thrice(ctx) == alone
  end

  # A mutant of `Other.double/1`, as the runs so far recorded it.
  defp mutant_id(root) do
    root
    |> Store.root()
    |> Path.join("runs/*/mutants.ndjson")
    |> Path.wildcard()
    |> Enum.flat_map(&(&1 |> File.read!() |> String.split("\n", trim: true)))
    |> Enum.map(&Jason.decode!(&1)["mutant"])
    |> Enum.find(&(&1["file"] == @other and &1["function"] == "double/1"))
    |> Map.fetch!("id")
  end
end
