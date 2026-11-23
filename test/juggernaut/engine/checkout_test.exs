defmodule Juggernaut.Engine.CheckoutTest do
  use ExUnit.Case, async: true

  alias Juggernaut.Engine.Checkout

  @moduletag :tmp_dir

  # A git runner answering from `answers` (args => output) and failing on anything else.
  defp git(answers) do
    fn args, _root ->
      case Map.fetch(answers, args) do
        {:ok, out} -> {:ok, out}
        :error -> {:error, "unexpected: #{Enum.join(args, " ")}"}
      end
    end
  end

  @head ["rev-parse", "--short=7", "HEAD"]
  @status ["status", "--porcelain", "--", "."]
  @diff ["diff", "HEAD", "--", "."]
  @untracked ["ls-files", "-z", "--others", "--exclude-standard", "--", "."]

  test "a clean tree records its commit and no dirt", %{tmp_dir: dir} do
    assert Checkout.read(dir, git(%{@head => "84d4297\n", @status => ""})) ==
             %{commit: "84d4297", dirty?: false, dirty_hash: nil}
  end

  test "a dirty tree's hash covers the diff and the untracked files' contents",
       %{tmp_dir: dir} do
    File.write!(Path.join(dir, "new.ex"), "one")

    answers = %{
      @head => "84d4297\n",
      @status => " M a.ex\n",
      @diff => "-a\n+b\n",
      @untracked => "new.ex\0"
    }

    first = Checkout.read(dir, git(answers))
    assert first.dirty? and first.commit == "84d4297"
    assert first.dirty_hash =~ ~r/\A[0-9a-f]{64}\z/
    assert Checkout.read(dir, git(answers)) == first

    File.write!(Path.join(dir, "new.ex"), "two")
    refute Checkout.read(dir, git(answers)).dirty_hash == first.dirty_hash

    refute Checkout.read(dir, git(%{answers | @diff => "-a\n+c\n"})).dirty_hash ==
             first.dirty_hash
  end

  test "a dirty hash survives a failing diff and an untracked file that vanished",
       %{tmp_dir: dir} do
    answers = %{@head => "84d4297\n", @status => "?? gone.ex\n", @untracked => "gone.ex\0"}
    assert %{dirty?: true, dirty_hash: hash} = Checkout.read(dir, git(answers))
    assert is_binary(hash)
  end

  test "without git or outside a repository nothing is recorded", %{tmp_dir: dir} do
    assert Checkout.read(dir, git(%{})) == %{commit: nil, dirty?: false, dirty_hash: nil}
    outside = Path.join(System.tmp_dir!(), "jg-no-repo-#{System.unique_integer([:positive])}")
    File.mkdir_p!(outside)
    on_exit(fn -> File.rm_rf!(outside) end)
    assert {:error, message} = Checkout.quiet(["rev-parse", "HEAD"], outside)
    assert message =~ "not a git repository"
    assert {:ok, version} = Checkout.quiet(["--version"], dir)
    assert version =~ "git version"
  end
end
