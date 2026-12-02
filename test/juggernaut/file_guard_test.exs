defmodule Juggernaut.FileGuardTest do
  # Only scratch directories: the working directory the guard protects is a scratch one
  # too (`:cwd`), never this VM's, which in a mutation worker is the live sandbox.
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Error
  alias Juggernaut.FileGuard

  @moduletag :tmp

  setup %{tmp_dir: dir} do
    root = Path.join(dir, "root")
    cwd = Path.join(dir, "elsewhere/cwd")
    File.mkdir_p!(root)
    File.mkdir_p!(cwd)
    %{root: root, cwd: cwd, guard: [root: root, caller: "the test", cwd: cwd]}
  end

  defp refusal(result) do
    assert {:error, %Error{category: "sandbox", retry: false, message: message} = error} =
             result

    assert error.details.caller == "the test"
    message
  end

  describe "refuses" do
    test "an empty or relative target, which resolves in the working directory", ctx do
      assert refusal(FileGuard.write("", "x", ctx.guard)) =~
               ~s(the test refused to touch "": the target is empty)

      assert refusal(FileGuard.write("mix.exs", "x", ctx.guard)) =~
               "the target is a relative path, which resolves in #{ctx.cwd}"

      assert refusal(FileGuard.rm(nil, ctx.guard)) =~ "the target is empty"
      refute File.exists?(Path.join(ctx.cwd, "mix.exs"))
    end

    test "a target outside the root, or naming ..", ctx do
      outside = Path.join(Path.dirname(ctx.root), "other/f")
      assert refusal(FileGuard.write(outside, "x", ctx.guard)) =~ "is outside #{ctx.root}"
      assert refusal(FileGuard.rm(Path.join(ctx.root, "../f"), ctx.guard)) =~ "names .."
      assert refusal(FileGuard.rm_rf(ctx.root, ctx.guard) |> Tuple.delete_at(2)) =~ "outside"
      refute File.exists?(outside)
    end

    test "a target reached through a symbolic link under the root", ctx do
      out = Path.join(Path.dirname(ctx.root), "out")
      File.mkdir_p!(out)
      :ok = File.ln_s(out, Path.join(ctx.root, "test"))
      target = Path.join(ctx.root, "test/tmp/.gitkeep")

      assert refusal(FileGuard.write(target, "", ctx.guard)) =~
               "reached through the symbolic link #{Path.join(ctx.root, "test")}"

      assert File.ls!(out) == []
      # The link itself is under the root and not reached through one: it may go.
      assert FileGuard.rm(Path.join(ctx.root, "test"), ctx.guard) == :ok
    end

    test "a target that is the working directory or holds it", ctx do
      # Only with project: true can the root hold the working directory at all.
      guard =
        ctx.guard
        |> Keyword.put(:cwd, Path.join(ctx.root, "sandbox/run"))
        |> Keyword.put(:project, true)

      File.mkdir_p!(Path.join(ctx.root, "sandbox/run"))

      assert refusal(FileGuard.rm_rf(Path.join(ctx.root, "sandbox"), guard) |> Tuple.delete_at(2)) =~
               "the target holds the working directory"

      assert File.dir?(Path.join(ctx.root, "sandbox/run"))
    end

    test "a root that is relative, empty, or the working directory or above it", ctx do
      guard = Keyword.put(ctx.guard, :root, "")
      assert refusal(FileGuard.write("/abs/f", "x", guard)) =~ "the root is empty"
      guard = Keyword.put(ctx.guard, :root, "sandbox")
      assert refusal(FileGuard.write("/abs/f", "x", guard)) =~ "the root is a relative path"

      for root <- [ctx.cwd, Path.dirname(ctx.cwd)] do
        guard = Keyword.put(ctx.guard, :root, root)

        assert refusal(FileGuard.write(Path.join(ctx.cwd, "mix.exs"), "x", guard)) =~
                 "the root holds the working directory, #{ctx.cwd}"

        assert refusal(FileGuard.mkdir_p(root, guard)) =~ "the root holds the working directory"
      end

      refute File.exists?(Path.join(ctx.cwd, "mix.exs"))
    end

    test "each operation, before it touches anything", ctx do
      bad = "relative"
      assert refusal(FileGuard.append(bad, "x", ctx.guard)) =~ "relative"
      assert refusal(FileGuard.mkdir_p(bad, ctx.guard)) =~ "relative"
      assert refusal(FileGuard.chmod(bad, 0o644, ctx.guard)) =~ "relative"
      assert refusal(FileGuard.touch(bad, 0, ctx.guard)) =~ "relative"
      ok = Path.join(ctx.root, "f")
      assert refusal(FileGuard.rename(bad, ok, ctx.guard)) =~ "relative"
      assert refusal(FileGuard.rename(ok, bad, ctx.guard)) =~ "relative"
      assert refusal(FileGuard.ln(bad, ok, ctx.guard)) =~ "relative"
      assert refusal(FileGuard.ln(ok, bad, ctx.guard)) =~ "relative"
      assert {:error, %Error{}, ^bad} = FileGuard.rm_rf(bad, ctx.guard)
      assert File.ls!(ctx.root) == []
    end
  end

  describe "allows" do
    test "a write under the root: replaced through a rename, never rewritten in place", ctx do
      target = Path.join(ctx.root, "a/mix.exs")
      assert FileGuard.write(target, "one", ctx.guard) == :ok
      # A hard link to the old file keeps what it had: the write made a new file.
      link = Path.join(ctx.root, "held")
      :ok = File.ln(target, link)
      assert FileGuard.write(target, "two", Keyword.put(ctx.guard, :mode, 0o600)) == :ok
      assert File.read!(target) == "two"
      assert File.read!(link) == "one"
      assert Bitwise.band(File.stat!(target).mode, 0o777) == 0o600
      assert File.ls!(Path.join(ctx.root, "a")) == ["mix.exs"]
    end

    test "the other operations under the root", ctx do
      file = Path.join(ctx.root, "d/f")
      assert FileGuard.append(file, "a", ctx.guard) == :ok
      assert FileGuard.append(file, "b", ctx.guard) == :ok
      assert File.read!(file) == "ab"
      assert FileGuard.chmod(file, 0o640, ctx.guard) == :ok
      assert Bitwise.band(File.stat!(file).mode, 0o777) == 0o640
      assert FileGuard.touch(file, 1_000_000_000, ctx.guard) == :ok
      assert File.stat!(file, time: :posix).mtime == 1_000_000_000
      assert FileGuard.ln(file, Path.join(ctx.root, "d/g"), ctx.guard) == :ok

      assert FileGuard.rename(Path.join(ctx.root, "d/g"), Path.join(ctx.root, "h"), ctx.guard) ==
               :ok

      assert FileGuard.rm(Path.join(ctx.root, "h"), ctx.guard) == :ok
      assert FileGuard.mkdir_p(ctx.root, ctx.guard) == :ok
      assert FileGuard.mkdir_p(Path.join(ctx.root, "e/f"), ctx.guard) == :ok
      assert {:ok, _removed} = FileGuard.rm_rf(Path.join(ctx.root, "d"), ctx.guard)
      assert File.ls!(ctx.root) == ["e"]
    end

    test "the project's own files with project: true, the root holding the cwd", ctx do
      guard = [root: ctx.cwd, caller: "the test", cwd: ctx.cwd, project: true]
      assert FileGuard.write(Path.join(ctx.cwd, ".juggernaut-triage.exs"), "[]", guard) == :ok
      assert refusal(FileGuard.rm_rf(ctx.cwd, guard) |> Tuple.delete_at(2)) =~ "outside"
    end

    test "a write that fails at the disk returns its reason and leaves no temporary file",
         ctx do
      File.write!(Path.join(ctx.root, "file"), "")
      assert {:error, posix} = FileGuard.write(Path.join(ctx.root, "file/x"), "x", ctx.guard)
      assert posix in [:eexist, :enotdir]
      assert File.ls!(ctx.root) == ["file"]
    end
  end
end
