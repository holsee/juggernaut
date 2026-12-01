defmodule Mix.Tasks.JuggernautTestedRunTest do
  @moduledoc """
  A weakened test is caught by the default `--changed` scope (HOL-138), end to end on a
  copy of `test/fixtures/plain_lib` committed to a git repository of its own: a gate run
  builds the coverage index, then a commit that only deletes an assertion from
  `core_test.exs` is run with no scope flag. Before, the changed scope held no source file
  and the gate passed on zero mutants; now it holds the functions the test covered, and
  the mutant the deleted assertion killed survives.
  """
  # Mix.shell/1 is global, so these tests run serially.
  use Juggernaut.IntegrationCase, async: false

  @moduletag :e2e

  alias Juggernaut.CLI
  alias Juggernaut.FixtureProject
  alias Juggernaut.PoolHelpers
  alias Juggernaut.Store
  alias Juggernaut.Store.Layout

  @moduletag timeout: 900_000
  @moduletag capture_log: true

  @core "lib/plain_lib/core.ex"
  @core_test "test/plain_lib/core_test.exs"

  setup_all do
    root = FixtureProject.copy!("plain_lib", "tested_plain_lib", git: true)
    cover = PoolHelpers.cover_root!("tested_plain_lib")
    Mix.shell(Mix.Shell.Process)

    on_exit(fn ->
      Mix.shell(Mix.Shell.IO)
      PoolHelpers.import_cover(cover)
    end)

    ctx = %{
      env: %{},
      root: root,
      deps_path: Mix.Project.deps_path(),
      worker_opts: PoolHelpers.cover_opts(cover),
      progress: fn _line -> :ok end
    }

    # A gate run of the core file probes its tests and writes the coverage index.
    baseline = run(ctx, ["--files", @core])

    git!(root, ["checkout", "-q", "-b", "work"])
    edit!(root, @core_test, "    assert Core.sign(3) == :positive\n", "")
    git!(root, ["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qam", "weaken"])

    weakened = run(ctx, [])

    # Without the index (a fresh clone), the test's conventional source file, whole.
    File.rm!(Layout.coverage_index_file(Store.root(root)))
    CLI.run(Mix.Tasks.Juggernaut, ~w(--dry-run --format agent), ctx)
    [plan] = drain(:info)

    %{baseline: baseline, weakened: weakened, unindexed: Jason.decode!(plan)}
  end

  defp git!(root, args) do
    {out, 0} = System.cmd("git", args, cd: root, stderr_to_stdout: true)
    out
  end

  defp edit!(root, file, from, to) do
    path = Path.join(root, file)
    content = File.read!(path)
    true = String.contains?(content, from)
    File.write!(path, String.replace(content, from, to, global: false))
  end

  defp run(ctx, argv) do
    code = CLI.run(Mix.Tasks.Juggernaut, argv ++ ~w(--workers 2 --format agent --seed 7), ctx)
    [json] = drain(:info)
    _errors = drain(:error)
    %{code: code, document: Jason.decode!(json)}
  end

  defp drain(kind) do
    receive do
      {:mix_shell, ^kind, [message]} -> [message | drain(kind)]
    after
      0 -> []
    end
  end

  defp sign_survivors(run) do
    for %{"function" => "PlainLib.Core.sign/1", "id" => id} <- run.document["survivors"],
        do: id
  end

  test "the gate ran the core before the test was weakened", %{baseline: baseline} do
    assert baseline.document["summary"]["counts"]["mutants"] > 0
    assert baseline.document["summary"]["scope"]["kind"] == "files"
  end

  test "a commit that only weakens a test fails the changed-scope gate",
       %{baseline: baseline, weakened: weakened} do
    summary = weakened.document["summary"]

    assert weakened.code == 1
    assert summary["scope"]["kind"] == "changed"
    assert summary["counts"]["mutants"] > 0
    assert [%{"rule" => "core", "file" => @core} | _] = summary["failures"]

    assert Enum.all?(weakened.document["survivors"], &(&1["file"] == @core))
    # The mutants the deleted assertion killed survive now.
    assert sign_survivors(weakened) -- sign_survivors(baseline) != []
  end

  test "without a coverage index the test's conventional source file is planned whole",
       %{unindexed: plan} do
    assert plan["kind"] == "plan"
    assert [%{"file" => @core}] = plan["by_file"]
  end
end
