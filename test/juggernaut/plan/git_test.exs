defmodule Juggernaut.Plan.GitTest do
  @moduledoc """
  The git queries of `Juggernaut.Plan.Git` that parse more than a path list, through a
  fake runner. The plan's tests run them against real repositories.
  """
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Error
  alias Juggernaut.Plan.Git

  defp runner(out) do
    parent = self()

    fn args, root ->
      send(parent, {:git, args, root})
      out
    end
  end

  # HOL-299 review H1: which changed files were added since the base, and the old path of
  # each rename, so require_index refuses only a test that existed at the base.
  describe "changes/3" do
    test "the added paths, a rename's and a copy's new path among them, and each rename's old path" do
      out =
        Enum.join(
          [
            "M",
            "test/edited_test.exs",
            "A",
            "test/new_test.exs",
            "D",
            "test/gone_test.exs",
            "R100",
            "test/old_test.exs",
            "test/moved_test.exs",
            "C075",
            "test/source_test.exs",
            "test/copy_test.exs",
            "T",
            "test/link_test.exs",
            ""
          ],
          <<0>>
        )

      assert Git.changes(runner({:ok, out}), "/repo", "abc") ==
               {:ok,
                %{
                  added:
                    MapSet.new(["test/new_test.exs", "test/moved_test.exs", "test/copy_test.exs"]),
                  renamed: %{"test/moved_test.exs" => "test/old_test.exs"}
                }}

      assert_received {:git, args, "/repo"}
      assert args == ["diff", "--name-status", "-z", "--relative", "-M", "abc"]
    end

    test "nothing changed is nothing added or renamed" do
      assert Git.changes(runner({:ok, ""}), "/repo", "abc") ==
               {:ok, %{added: MapSet.new(), renamed: %{}}}
    end

    test "a failure is a usage error naming the base" do
      assert {:error, %Error{type: :usage, message: message}} =
               Git.changes(runner({:error, "bad object abc"}), "/repo", "abc")

      assert message =~ "cannot diff against abc: bad object abc"
    end
  end

  describe "at?/4" do
    test "asks for the one path, and takes no other for it" do
      for {out, at?} <- [{"lib/a.ex\0", true}, {"", false}, {"lib\0", false}] do
        assert Git.at?(runner({:ok, out}), "/repo", "abc", "lib/a.ex") == {:ok, at?}
      end

      assert_received {:git, args, "/repo"}
      assert args == ["ls-tree", "--name-only", "-z", "abc", "--", "lib/a.ex"]
    end

    test "a failure is a usage error naming the file and the base" do
      assert {:error, %Error{type: :usage, message: message}} =
               Git.at?(runner({:error, "bad"}), "/repo", "abc", "a")

      assert message =~ "cannot look for a at abc: bad"
    end
  end

  # HOL-461: a test's content at the base, to tell whether the coverage index has seen it.
  describe "content/4" do
    test "asks for the file as a checkout writes it" do
      assert Git.content(runner({:ok, "text\n"}), "/repo", "abc", "test/a_test.exs") ==
               {:ok, "text\n"}

      assert_received {:git, ["cat-file", "--filters", "abc:./test/a_test.exs"], "/repo"}
    end

    test "a failure is a usage error naming the file and the base" do
      assert {:error, %Error{type: :usage, message: message}} =
               Git.content(runner({:error, "bad"}), "/repo", "abc", "a")

      assert message =~ "cannot read a at abc: bad"
    end

    @tag :tmp
    test "the path is relative to a project in a subdirectory, the line endings the checkout's",
         %{tmp_dir: dir} do
      git = fn args -> {_out, 0} = System.cmd("git", args, cd: dir, stderr_to_stdout: true) end
      File.mkdir_p!(Path.join(dir, "app/test"))
      File.write!(Path.join(dir, "app/test/a b_test.exs"), "one\ntwo\n")
      git.(["init", "-q", "-b", "main"])
      git.(["config", "core.autocrlf", "true"])
      git.(["add", "."])
      git.(["-c", "user.email=t@t", "-c", "user.name=t", "commit", "-qm", "init"])

      app = Path.join(dir, "app")

      assert Git.content(&Git.run/2, app, "main", "test/a b_test.exs") ==
               {:ok, "one\r\ntwo\r\n"}

      assert Git.at?(&Git.run/2, app, "main", "test/a b_test.exs") == {:ok, true}
      assert Git.at?(&Git.run/2, app, "main", "test/b_test.exs") == {:ok, false}
    end
  end
end

defmodule Juggernaut.Plan.GitMissingTest do
  # PATH is the whole VM's, so nothing else may run beside this.
  use Juggernaut.UnitCase, async: false

  alias Juggernaut.Plan.Git

  test "run/2 says that git is not installed" do
    path = System.get_env("PATH")
    on_exit(fn -> System.put_env("PATH", path) end)
    System.put_env("PATH", "/nowhere")
    assert Git.run(["status"], ".") == {:error, "git is not installed"}
  end
end
