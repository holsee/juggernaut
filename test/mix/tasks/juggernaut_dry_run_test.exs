defmodule Mix.Tasks.JuggernautDryRunTest do
  # Mix.shell/1 is global, so these tests run serially.
  use Juggernaut.UnitCase, async: false

  alias Juggernaut.CLI
  alias Juggernaut.Store
  alias Juggernaut.Store.Layout

  @fixture Path.expand("../../fixtures/plain_lib", __DIR__)

  setup do
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(Mix.Shell.IO) end)
    :ok
  end

  defp run(argv, root \\ @fixture, extra \\ %{}) do
    code = CLI.run(Mix.Tasks.Juggernaut, argv, Map.merge(%{env: %{}, root: root}, extra))
    {code, messages(:info), messages(:error)}
  end

  defp messages(kind) do
    receive do
      {:mix_shell, ^kind, [message]} -> [message | messages(kind)]
    after
      0 -> []
    end
  end

  test "--dry-run --full on plain_lib prints the exact inventory" do
    assert {0, [output], []} = run(~w(--dry-run --full))

    assert output == """
           Dry run: gate lane, scope full, 4 files planned, 3 with mutants
           72 mutants (3 ignored), 3 compile-time sites not mutated
           estimate [E]: no recorded run to estimate from

           file                     mutants  ignored  compile-time
           lib/plain_lib/core.ex         25        0             3
           lib/plain_lib/lookup.ex        9        0             0
           lib/plain_lib/query.ex         0        0             0
           lib/plain_lib/text.ex         38        3             0

           operator      mutants
           operand_swap        3
           relational          9
           conditional         8
           integer             8
           string              8
           atom                4
           convention          2
           tuple               2
           collection          1
           string_call         1
           string_byte         1
           call_removal        1
           numeric             2
           return_value       19
           clause_drop         3

           warnings:
             2 mutare:ignore comments were honoured (lib/plain_lib/text.ex:6, lib/plain_lib/text.ex:17) only because the default ignore_prefixes lists mutare:ignore, which 1.0 drops: write juggernaut:ignore with a reason instead, or list "mutare:ignore" in ignore_prefixes to keep them\
           """
  end

  test "--format agent prints one JSON document with keys in a stable order" do
    assert {0, [json], []} = run(~w(--dry-run --full --format agent))
    document = Jason.decode!(json, objects: :ordered_objects)

    assert Enum.map(document.values, &elem(&1, 0)) ==
             ~w(format kind lane scope counts by_file by_operator warnings size)

    assert document["kind"] == "plan"

    assert document["counts"].values == [
             {"files", 4},
             {"mutants", 72},
             {"ignored", 3},
             {"compile_time", 3}
           ]

    text = Enum.find(document["by_file"], &(&1["file"] == "lib/plain_lib/text.ex"))
    assert text["mutants"] == 38
    assert text["ignored"] == 3
    assert text["by_operator"]["string"] == 8
  end

  test "--core adds the core files to a named file, and says so in both formats" do
    assert {0, [output], []} = run(~w(--dry-run --core lib/plain_lib/lookup.ex))
    assert output =~ "Dry run: gate lane, scope files + core, 2 files planned, 2 with mutants"
    assert output =~ ~r/lib\/plain_lib\/core\.ex\s+25/
    assert output =~ ~r/lib\/plain_lib\/lookup\.ex\s+9/

    assert {0, [json], []} =
             run(~w(--dry-run --core --files lib/plain_lib/lookup.ex --format agent))

    assert %{"scope" => %{"kind" => "files", "core" => true}} = Jason.decode!(json)
  end

  test "the inner lane keeps one mutant per line outside core files" do
    assert {0, [output], []} = run(~w(--dry-run --full --lane inner))
    assert output =~ "37 mutants (3 ignored)"
    assert output =~ ~r/lib\/plain_lib\/core\.ex\s+25/
    assert output =~ ~r/lib\/plain_lib\/text\.ex\s+10\s+3/
  end

  describe "size" do
    @describetag :tmp

    test "estimates from the history and says when the plan is over plan_limit",
         %{tmp_dir: dir} do
      File.mkdir_p!(Path.join(dir, "lib"))
      File.write!(Path.join(dir, "lib/a.ex"), "defmodule A do\n  def f(x), do: x + 1\nend\n")
      File.write!(Path.join(dir, ".juggernaut.exs"), "[plan_limit: 2]")

      record = %{
        "format" => 1,
        "run_id" => "20261201T000000Z-0001",
        "error" => nil,
        "counts" => %{"killed" => 10},
        "phases" => [%{"name" => "probe", "ms" => 2_000}, %{"name" => "mutants", "ms" => 500}]
      }

      history = Layout.history_file(Store.root(dir))
      File.mkdir_p!(Path.dirname(history))
      File.write!(history, Jason.encode!(record) <> "\n")

      assert {0, [output], []} = run(~w(--dry-run --full), dir)
      assert output =~ "estimate [E] from 1 recorded run: 2."
      assert output =~ "50 ms to 50 ms per mutant"
      assert output =~ "over plan_limit (2): a run needs --size-ok or a narrower scope"

      assert {0, [json], []} = run(~w(--dry-run --full --format agent), dir)
      size = Jason.decode!(json)["size"]
      assert %{"plan_limit" => 2, "over" => true, "mutants" => mutants} = size
      assert mutants > 2
      assert size["estimate"]["per_mutant_ms"] == %{"p50" => 50, "min" => 50, "max" => 50}
      assert size["estimate"]["wall_ms"]["p50"] == 2_000 + 50 * mutants

      File.write!(Path.join(dir, ".juggernaut.exs"), "[plan_limit: :none]")
      assert {0, [json], []} = run(~w(--dry-run --full --format agent), dir)
      assert %{"plan_limit" => "none", "over" => false} = Jason.decode!(json)["size"]
    end
  end

  describe "ignore problems" do
    @moduletag :tmp

    defp project(dir, source, config \\ "[]") do
      File.mkdir_p!(Path.join(dir, "lib"))
      File.write!(Path.join(dir, "lib/a.ex"), source)
      File.write!(Path.join(dir, ".juggernaut.exs"), config)
      dir
    end

    # F1 of the 0.6.0 review (HOL-212): a widened plan that is refused says what widened it.
    test "a refused widened plan names the file that widened it first", %{tmp_dir: dir} do
      dir =
        project(dir, "defmodule A do\n  def f, do: 1 # juggernaut:ignore\nend\n", "[core: [A]]")

      File.write!(Path.join(dir, "mix.exs"), "# mix\n")
      git = &System.cmd("git", ["-c", "user.email=t@t", "-c", "user.name=t" | &1], cd: dir)
      {_out, 0} = git.(["init", "-q", "-b", "main"])
      {_out, 0} = git.(["add", "."])
      {_out, 0} = git.(["commit", "-qm", "init"])
      {_out, 0} = git.(["checkout", "-qb", "work"])
      File.write!(Path.join(dir, "mix.exs"), "# mix changed\n")

      assert {2, [], [warning, error]} = run(~w(--dry-run), dir)
      assert warning =~ "warning: mix.exs changed, so the changed scope adds the core"
      assert error =~ "invalid ignore comments"
    end

    test "an ignore error is exit 2 naming the file and line", %{tmp_dir: dir} do
      dir = project(dir, "defmodule A do\n  def f, do: 1 # mutare:ignore[integer:nope]\nend\n")
      assert {2, [], [message]} = run(~w(--dry-run --full), dir)
      assert message =~ "lib/a.ex:2: unknown label \"nope\" for integer"
    end

    test "warnings are reported; under strict_ignores they are exit 2", %{tmp_dir: dir} do
      dir = project(dir, "defmodule A do\n  def f, do: 1 # mutare:ingore\nend\n")
      assert {0, [output], []} = run(~w(--dry-run --full), dir)
      assert output =~ "warnings:\n  lib/a.ex:2: # mutare:ingore: not a known mutare: directive"

      assert {2, [], [message]} = run(~w(--dry-run --full --strict-ignores), dir)
      assert message =~ "lib/a.ex:2:"
      File.write!(Path.join(dir, ".juggernaut.exs"), "[strict_ignores: true]")
      assert {2, [], [_message]} = run(~w(--dry-run --full), dir)
    end

    test "under strict_ignores a route that matched no call stays a warning", %{tmp_dir: dir} do
      dir = project(dir, "defmodule A do\n  def f, do: 1\nend\n", "[raw_calls: [{Nope, :never}]]")
      assert {0, [output], []} = run(~w(--dry-run --full --strict-ignores), dir)
      assert output =~ "route {Nope, :never} matched no call"
    end

    test "the agent format reports an ignore error as the error document", %{tmp_dir: dir} do
      dir = project(dir, "defmodule A do\n  def f, do: 1 # juggernaut:ignore\nend\n")

      assert {2, [json], ["error: invalid ignore comments:" <> _issues]} =
               run(~w(--dry-run --full --format agent), dir)

      assert %{"kind" => "error", "error" => %{"type" => "usage", "issues" => [issue]}} =
               Jason.decode!(json)

      assert issue["code"] == "missing_reason"
    end
  end

  describe "scopes needing git" do
    @moduletag :tmp

    test "without git, the default scope is exit 2 and says to name files", %{tmp_dir: dir} do
      File.mkdir_p!(Path.join(dir, "lib"))
      no_git = [git: fn _args, _root -> {:error, "not a git repository"} end]
      assert {2, [], [message]} = run(~w(--dry-run), dir, %{plan_opts: no_git})
      assert message =~ "not a git repository"
      assert message =~ "--files"
    end

    test "the inner lane's default scope is the changed clauses since base", %{tmp_dir: dir} do
      File.mkdir_p!(Path.join(dir, "lib"))
      parent = self()

      git = fn args, _root ->
        send(parent, {:git, args})
        if hd(args) == "merge-base", do: {:ok, "abc123\n"}, else: {:ok, ""}
      end

      assert {0, [output], []} = run(~w(--dry-run --lane inner), dir, %{plan_opts: [git: git]})
      assert output =~ "scope since (main)"
      assert_received {:git, ["merge-base", "main", "HEAD"]}
      assert_received {:git, ["diff", "-U0" | _rest]}
    end

    # HOL-299: a changed test the index does not know is followed by name and warned of;
    # --require-index refuses it, and leaves --since (which follows no tests) alone.
    test "--require-index refuses a changed test the index does not know", %{tmp_dir: dir} do
      git = fn args -> {_out, 0} = System.cmd("git", args, cd: dir, stderr_to_stdout: true) end
      id = ["-c", "user.email=t@t", "-c", "user.name=t"]
      File.mkdir_p!(Path.join(dir, "lib"))
      File.mkdir_p!(Path.join(dir, "test"))
      File.write!(Path.join(dir, "lib/a.ex"), "defmodule A do\n  def f(x), do: x + 1\nend\n")
      File.write!(Path.join(dir, "test/a_test.exs"), "a")
      git.(["init", "-q", "-b", "main"])
      git.(["add", "."])
      git.(id ++ ["commit", "-qm", "init"])
      git.(["checkout", "-qb", "work"])
      File.write!(Path.join(dir, "test/a_test.exs"), "weakened")
      git.(id ++ ["commit", "-qam", "weaken"])
      unindexed = %{plan_opts: [index: nil]}

      assert {0, [output], []} = run(~w(--dry-run), dir, unindexed)

      assert output =~
               "test/a_test.exs: the coverage index does not know the changed test " <>
                 "test/a_test.exs, so it is followed by name: lib/a.ex, whole"

      assert {0, [json], []} = run(~w(--dry-run --format agent), dir, unindexed)

      assert [%{"code" => "test_followed_by_name", "file" => "test/a_test.exs"}] =
               Jason.decode!(json)["warnings"]

      assert {2, [], [message]} = run(~w(--dry-run --require-index), dir, unindexed)
      assert message =~ "require_index: the coverage index does not know the changed test"
      assert message =~ "files test/a_test.exs, which existed at the base, so"

      assert {0, [_output], []} = run(~w(--dry-run --since main --require-index), dir, unindexed)

      File.write!(Path.join(dir, ".juggernaut.exs"), "[require_index: true]")
      assert {2, [], [_message]} = run(~w(--dry-run), dir, unindexed)

      # The flag wins over the config either way (HOL-299 review H2).
      assert {0, [_output], []} = run(~w(--dry-run --no-require-index), dir, unindexed)
      File.write!(Path.join(dir, ".juggernaut.exs"), "[require_index: false]")
      assert {2, [], [_message]} = run(~w(--dry-run --require-index), dir, unindexed)

      # A test added since the base had no coverage to lose: warned of, never refused.
      File.write!(Path.join(dir, "test/a_test.exs"), "a")
      File.write!(Path.join(dir, "test/b_test.exs"), "b")
      git.(["add", "."])
      git.(id ++ ["commit", "-qm", "restore a, add b"])
      assert {0, [output], []} = run(~w(--dry-run --require-index), dir, unindexed)
      assert output =~ "the coverage index does not know the changed test test/b_test.exs"
      refute output =~ "test/a_test.exs"
    end

    test "--since with files diffs only those files", %{tmp_dir: dir} do
      File.mkdir_p!(Path.join(dir, "lib"))
      File.write!(Path.join(dir, "lib/a.ex"), "defmodule A do\n  def f(x), do: x + 1\nend\n")
      parent = self()

      git = fn args, _root ->
        send(parent, {:git, args})
        if hd(args) == "merge-base", do: {:ok, "abc123\n"}, else: {:ok, ""}
      end

      assert {0, [output], []} =
               run(~w(--dry-run --since v1 lib/a.ex), dir, %{plan_opts: [git: git]})

      assert output =~ "scope since (v1), 0 files"
      assert_received {:git, ["merge-base", "v1", "HEAD"]}
      assert_received {:git, ["diff" | args]}
      assert List.last(args) == ":(literal)lib/a.ex"
    end
  end
end
