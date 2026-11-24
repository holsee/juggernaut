defmodule Juggernaut.Cache.WeakeningTest do
  use ExUnit.Case, async: true

  alias Juggernaut.Cache.Weakening

  defp diff(file, lines, header \\ []) do
    Enum.join(
      ["diff --git a/#{file} b/#{file}"] ++
        header ++ ["--- a/#{file}", "+++ b/#{file}", "@@ -1 +1 @@"] ++ lines,
      "\n"
    )
  end

  defp kinds(patch, excluded \\ []),
    do: patch |> Weakening.findings(excluded) |> Enum.map(&{&1.kind, &1.file})

  test "an edit inside a test module that keeps its assertions weakens nothing" do
    patch =
      diff("test/a_test.exs", [
        "-    assert total([1]) == 1",
        "+    assert total([1, 2]) == 3",
        "+    refute empty?([1])"
      ])

    assert kinds(patch) == []
  end

  test "deleted assertions are a finding of their file" do
    patch =
      diff("test/a_test.exs", [
        "-    assert total([1]) == 1",
        "-    assert_receive {:done, _}",
        "+    total([1])"
      ])

    assert [%{kind: :assertions_deleted, file: "test/a_test.exs", detail: "2 assertions removed"}] =
             Weakening.findings(patch, [])
  end

  test "a skip tag, an excluded tag and ExUnit configured in a test module are findings" do
    assert kinds(diff("test/a_test.exs", ["+  @tag :skip"])) == [{:skip_tag, "test/a_test.exs"}]

    assert kinds(diff("test/a_test.exs", ["+  @moduletag :slow"]), ["slow"]) ==
             [{:skip_tag, "test/a_test.exs"}]

    assert kinds(diff("test/a_test.exs", ["+  @describetag skip: true"])) ==
             [{:skip_tag, "test/a_test.exs"}]

    assert kinds(diff("test/a_test.exs", ["+  ExUnit.configure(exclude: [:x])"])) ==
             [{:exunit_configured, "test/a_test.exs"}]
  end

  test "a tag quoted inside a test does not count" do
    assert kinds(diff("test/a_test.exs", [~s{+    assert inspect(x) == "@tag :skip"}])) == []
  end

  test "a deleted test module, a support change and a binary change are findings" do
    deleted = diff("test/a_test.exs", ["-  test \"x\" do"], ["deleted file mode 100644"])
    assert {:test_deleted, "test/a_test.exs"} in kinds(deleted)

    assert kinds(diff("test/support/helper.ex", ["+  def x, do: 1"])) ==
             [{:support_changed, "test/support/helper.ex"}]

    assert kinds(diff("config/test.exs", ["+config :a, b: 1"])) ==
             [{:support_changed, "config/test.exs"}]

    binary =
      "diff --git a/test/x.bin b/test/x.bin\nBinary files a/test/x.bin and b/test/x.bin differ"

    assert {:binary, "test/x.bin"} in kinds(binary)
  end

  test "several files are judged each on its own" do
    patch =
      diff("test/a_test.exs", ["-    assert a()", "+    assert b()"]) <>
        "\n" <> diff("test/b_test.exs", ["-    refute c()"])

    assert kinds(patch) == [{:assertions_deleted, "test/b_test.exs"}]
  end

  test "excluded_tags/1 reads the tags the test helper excludes" do
    assert Weakening.excluded_tags({:ok, "ExUnit.start(exclude: [:slow, :db])"}) == ["slow", "db"]
    assert Weakening.excluded_tags({:error, :enoent}) == []
  end

  describe "check/4 against a git repository" do
    setup do
      root = Path.join(System.tmp_dir!(), "jg-weak-#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join(root, "test"))
      git = fn args -> System.cmd("git", args, cd: root, stderr_to_stdout: true) end
      {_out, 0} = git.(["init", "-q"])

      File.write!(
        Path.join(root, "test/a_test.exs"),
        "defmodule ATest do\n  test \"a\", do: assert(1)\nend\n"
      )

      {_out, 0} = git.(["add", "."])

      {_out, 0} =
        git.(["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "init"])

      {sha, 0} = git.(["rev-parse", "HEAD"])
      on_exit(fn -> File.rm_rf!(root) end)
      %{root: root, sha: String.trim(sha)}
    end

    test "an unchanged tree has no findings", %{root: root, sha: sha} do
      assert Weakening.check(root, [sha], ["test"]) == %{findings: [], failed: []}
    end

    test "a skip tag added since the commit is a finding of that commit", %{root: root, sha: sha} do
      File.write!(
        Path.join(root, "test/a_test.exs"),
        "defmodule ATest do\n  @tag :skip\n  test \"a\", do: assert(1)\nend\n"
      )

      assert %{findings: [%{kind: :skip_tag, file: "test/a_test.exs", commit: ^sha}], failed: []} =
               Weakening.check(root, [sha], ["test"])
    end

    test "an untracked test file is read as added lines", %{root: root, sha: sha} do
      File.write!(
        Path.join(root, "test/b_test.exs"),
        "defmodule BTest do\n  @moduletag :skip\nend\n"
      )

      assert %{findings: [%{kind: :skip_tag, file: "test/b_test.exs"}]} =
               Weakening.check(root, [sha], ["test"])
    end

    test "a commit git does not know cannot be checked", %{root: root} do
      assert Weakening.check(root, ["0000000000000000000000000000000000000000"], ["test"]) ==
               %{findings: [], failed: ["0000000000000000000000000000000000000000"]}
    end
  end
end
