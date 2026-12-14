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
end
