defmodule Juggernaut.Cache.WeakeningTest do
  use Juggernaut.UnitCase, async: true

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

  test "findings come file by file in patch order, each with no commit" do
    patch =
      diff("test/z_test.exs", ["-    assert z()"]) <>
        "\n" <> diff("test/a_test.exs", ["-    refute a()"])

    assert kinds(patch) == [
             {:assertions_deleted, "test/z_test.exs"},
             {:assertions_deleted, "test/a_test.exs"}
           ]

    assert Enum.all?(Weakening.findings(patch, []), &(&1.commit == nil))
  end

  test "removed lines that are not assertions, and tags nothing excludes, weaken nothing" do
    assert kinds(diff("test/a_test.exs", ["-    x = 1", "-    y = 2"])) == []
    assert kinds(diff("test/a_test.exs", ["+  @tag :fast"]), ["slow"]) == []
  end

  test "a binary change is found among other header lines" do
    binary =
      Enum.join(
        [
          "diff --git a/test/x_test.exs b/test/x_test.exs",
          "index 1111111..2222222 100644",
          "Binary files a/test/x_test.exs and b/test/x_test.exs differ"
        ],
        "\n"
      )

    assert kinds(binary) == [{:binary, "test/x_test.exs"}]
  end

  test "a renamed file is named by its test-module side, and odd headers as written" do
    renamed = "diff --git a/test/a_test.exs b/test/a_test.ex\n+x"
    assert kinds(renamed) == [{:support_changed, "test/a_test.ex"}]

    moved = "diff --git a/test/support/x.ex b/test/x_test.exs\n+x"
    assert kinds(moved) == [{:support_changed, "test/support/x.ex"}]

    quoted = ~s(diff --git "a/test/q\\"t_test.exs" "b/test/q\\"t_test.exs"\n+x)

    assert kinds(quoted) == [
             {:support_changed, ~s("a/test/q\\"t_test.exs" "b/test/q\\"t_test.exs")}
           ]

    assert kinds("diff --git x y\n+x") == [{:support_changed, "x y"}]
  end

  test "excluded_tags/1 reads every literal exclude list, as atoms or keyword keys" do
    assert Weakening.excluded_tags({:ok, "ExUnit.start(exclude: [:slow, :db])"}) == ["slow", "db"]

    assert Weakening.excluded_tags({:ok, "ExUnit.configure(exclude: [slow: true, db: 1])"}) ==
             ["slow", "db"]

    helper = "ExUnit.configure(exclude: [:a])\nExUnit.start(exclude: [\"x\", {\"y\", 1}, :b])"
    assert Weakening.excluded_tags({:ok, helper}) == ["a", "b"]
    assert Weakening.excluded_tags({:ok, "ExUnit.start(exclude: tags)"}) == []
    assert Weakening.excluded_tags({:ok, "ExUnit.start(exclude: [:a"}) == []
    assert Weakening.excluded_tags({:error, :enoent}) == []
  end

  describe "check/4 against a git repository" do
    setup do
      root = Juggernaut.TestPaths.unique_tmp("jg-weak")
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

    test "config, the helper's excluded tags and repeated commits", %{root: root, sha: sha} do
      File.mkdir_p!(Path.join(root, "config"))
      File.write!(Path.join(root, "config/test.exs"), "import Config\n")
      File.write!(Path.join(root, "test/test_helper.exs"), "ExUnit.start(exclude: [:slow])\n")

      File.write!(
        Path.join(root, "test/a_test.exs"),
        "defmodule ATest do\n  @tag :slow\n  test \"a\", do: assert(1)\nend\n"
      )

      assert %{findings: findings, failed: []} = Weakening.check(root, [sha, sha], ["test"])

      assert Enum.map(findings, &{&1.kind, &1.file}) == [
               {:skip_tag, "test/a_test.exs"},
               {:support_changed, "config/test.exs"},
               {:support_changed, "test/test_helper.exs"}
             ]
    end

    test "findings and failures keep the order of the commits", %{root: root, sha: sha} do
      git = fn args -> System.cmd("git", args, cd: root, stderr_to_stdout: true) end
      File.write!(Path.join(root, "test/a_test.exs"), "defmodule ATest do\nend\n")
      {_out, 0} = git.(["add", "."])
      {_out, 0} = git.(["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "b"])
      {second, 0} = git.(["rev-parse", "HEAD"])
      second = String.trim(second)
      File.write!(Path.join(root, "test/b_test.exs"), "defmodule BTest do\n  @tag :skip\nend\n")

      assert %{findings: findings} = Weakening.check(root, [second, sha], ["test"])

      assert Enum.map(findings, &{&1.commit, &1.file}) ==
               [{second, "test/b_test.exs"}, {sha, "test/b_test.exs"}]

      unknown = [
        "1111111111111111111111111111111111111111",
        "0000000000000000000000000000000000000000"
      ]

      assert Weakening.check(root, unknown, ["test"]).failed == unknown
    end

    test "untracked files: ignored ones and those outside the paths are not read, an unreadable one is binary",
         %{root: root, sha: sha} do
      File.write!(Path.join(root, ".gitignore"), "test/ignored_test.exs\n")
      File.write!(Path.join(root, "test/ignored_test.exs"), "@tag :skip\n")
      # Named so that a dropped `--` would read it as a path.
      File.mkdir_p!(Path.join(root, "juggernaut"))
      File.write!(Path.join(root, "juggernaut/x_test.exs"), "@tag :skip\n")
      File.ln_s!(Path.join(root, "missing"), Path.join(root, "test/link_test.exs"))

      assert %{findings: [%{kind: :binary, file: "test/link_test.exs"}]} =
               Weakening.check(root, [sha], ["test"])
    end

    test "tracked changes come before untracked files", %{root: root, sha: sha} do
      File.write!(Path.join(root, "test/a_test.exs"), "defmodule ATest do\n  @tag :skip\nend\n")
      File.write!(Path.join(root, "test/0_test.exs"), "defmodule ZTest do\n  @tag :skip\nend\n")

      assert %{findings: findings} = Weakening.check(root, [sha], ["test"])
      assert Enum.map(findings, & &1.file) == ["test/a_test.exs", "test/0_test.exs"]
    end

    test "a commit git does not know cannot be checked", %{root: root} do
      assert Weakening.check(root, ["0000000000000000000000000000000000000000"], ["test"]) ==
               %{findings: [], failed: ["0000000000000000000000000000000000000000"]}
    end
  end
end
