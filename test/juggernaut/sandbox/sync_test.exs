defmodule Juggernaut.Sandbox.SyncTest do
  @moduledoc """
  `Juggernaut.Sandbox.Sync` on its own, on scratch directories only: what an incremental
  sync reads again and writes, its restore (HOL-166), and how it goes through the file
  guard. Every working directory given to it is a scratch one (`:cwd`).
  """
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Error
  alias Juggernaut.FakeFileGuard
  alias Juggernaut.FileGuard
  alias Juggernaut.Sandbox.Sync

  @moduletag :tmp

  setup %{tmp_dir: dir} do
    root = Path.join(dir, "project")
    sandbox = Path.join(dir, "build/sandbox")
    write(root, "lib/a.ex", "defmodule A do\nend\n")
    write(root, "lib/b.ex", "defmodule B do\nend\n")
    write(root, "test/a_test.exs", "# a test\n")
    %{root: root, sandbox: sandbox, cwd: Path.join(dir, "cwd")}
  end

  defp write(root, rel, content) do
    path = Path.join(root, rel)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
  end

  defp sync(ctx, opts \\ []),
    do:
      Sync.run(ctx.root, ctx.sandbox, Keyword.merge([dirs: ["lib", "test"], cwd: ctx.cwd], opts))

  defp manifest(ctx), do: ctx.sandbox |> Sync.manifest() |> File.read!() |> Jason.decode!()
  defp sandbox_file(ctx, rel), do: File.read!(Path.join(ctx.sandbox, rel))

  # The sandbox's lib/ made a link to an empty directory beside it, whose removal fails
  # with :eacces: as root no real removal can be made to fail.
  defp unremovable_link(ctx) do
    outside = Path.join(Path.dirname(ctx.sandbox), "outside")
    File.mkdir_p!(outside)
    lib = Path.join(ctx.sandbox, "lib")
    File.rm_rf!(lib)
    :ok = File.ln_s(outside, lib)

    FakeFileGuard.script(%{
      rm: fn [target, guard] ->
        if target == lib, do: {:error, :eacces}, else: FileGuard.rm(target, guard)
      end
    })

    {lib, outside}
  end

  test "hash/1 is the lower-case hex SHA-256 the manifest records" do
    assert Sync.hash("x") == "2d711642b726b04401627ca9fbac32f5c8530fb1903cc4db02258717921a4881"
  end

  describe "run/3" do
    test "writes in path order, then keeps what is unchanged", ctx do
      # More than 32 inputs: a set of them has no order of its own.
      for n <- 1..40, do: write(ctx.root, "lib/n/m#{n}.ex", "# #{n}\n")
      assert {:ok, %{written: written, deleted: [], kept: 0}} = sync(ctx)
      assert written == Enum.sort(written)
      assert length(written) == 43

      assert {:ok, %{written: [], deleted: [], kept: 43}} = sync(ctx)
    end

    test "with no :dirs only the named root files are inputs", ctx do
      write(ctx.root, "mix.exs", "# mix\n")

      assert {:ok, %{written: ["mix.exs"]}} =
               Sync.run(ctx.root, ctx.sandbox, files: ["mix.exs"], cwd: ctx.cwd)
    end

    test "a file whose recorded size, mtime and mode still hold is not read again", ctx do
      {:ok, _report} = sync(ctx)
      path = Path.join(ctx.sandbox, "lib/a.ex")
      %{mtime: mtime} = File.stat!(path, time: :posix)
      # Changed in place, same size and mtime: the known limit of the stat check.
      File.write!(path, String.replace(File.read!(path), "A", "Z"))
      File.touch!(path, mtime)

      assert {:ok, %{written: []}} = sync(ctx)
      assert sandbox_file(ctx, "lib/a.ex") == "defmodule Z do\nend\n"
    end

    test "an input whose recorded size, mtime and mode still hold is not read again", ctx do
      {:ok, _report} = sync(ctx)
      path = Path.join(ctx.root, "lib/a.ex")
      %{mtime: mtime} = File.stat!(path, time: :posix)
      # Changed in place, same size and mtime: the same limit, on the input's side.
      File.write!(path, String.replace(File.read!(path), "A", "Z"))
      File.touch!(path, mtime)

      assert {:ok, %{written: []}} = sync(ctx)
      assert sandbox_file(ctx, "lib/a.ex") == "defmodule A do
end
"
    end

    test "an input touched but unchanged is compared by its hash, the sandbox file unread",
         ctx do
      {:ok, _report} = sync(ctx)
      target = Path.join(ctx.sandbox, "lib/a.ex")
      %{mtime: mtime} = File.stat!(target, time: :posix)
      # The sandbox file changed in place, its record still holding, as above.
      File.write!(target, String.replace(File.read!(target), "A", "Z"))
      File.touch!(target, mtime)
      File.touch!(Path.join(ctx.root, "lib/a.ex"), mtime + 10)

      assert {:ok, %{written: []}} = sync(ctx)
      assert sandbox_file(ctx, "lib/a.ex") == "defmodule Z do
end
"
    end

    test "a sandbox file changed since is read, compared and written again", ctx do
      {:ok, _report} = sync(ctx)
      File.write!(Path.join(ctx.sandbox, "lib/a.ex"), "changed by a test\n")
      assert {:ok, %{written: ["lib/a.ex"]}} = sync(ctx)
      assert sandbox_file(ctx, "lib/a.ex") == "defmodule A do\nend\n"
    end

    test "the manifest records an override's hash, and none for a plain file", ctx do
      overrides = %{"lib/a.ex" => "defmodule A do\n  # rendered\nend\n"}
      {:ok, _report} = sync(ctx, overrides: overrides)
      files = manifest(ctx)["files"]
      assert files["lib/a.ex"]["override"] == Sync.hash(overrides["lib/a.ex"])
      assert files["lib/b.ex"]["override"] == nil
      assert {:ok, %{written: [], kept: 3}} = sync(ctx, overrides: overrides)
    end

    test "an override with no file of its own gets the default mode", ctx do
      overrides = %{"lib/gen.ex" => "defmodule Gen do\nend\n"}
      assert {:ok, %{written: written}} = sync(ctx, overrides: overrides)
      assert "lib/gen.ex" in written
      assert sandbox_file(ctx, "lib/gen.ex") == "defmodule Gen do\nend\n"
    end

    test "a rewrite moves the mtime on; an old one is not set back", ctx do
      {:ok, _report} = sync(ctx)
      path = Path.join(ctx.sandbox, "lib/a.ex")
      File.touch!(path, 1_000_000_000)
      write(ctx.root, "lib/a.ex", "defmodule A do\n  @moduledoc false\nend\n")

      assert {:ok, %{written: ["lib/a.ex"]}} = sync(ctx)
      assert File.stat!(path, time: :posix).mtime > 1_000_000_000
    end

    test "a stale file goes, and one already gone is no error", ctx do
      {:ok, _report} = sync(ctx)
      File.rm!(Path.join(ctx.root, "lib/b.ex"))
      File.rm!(Path.join(ctx.sandbox, "lib/b.ex"))
      assert {:ok, %{deleted: ["lib/b.ex"]}} = sync(ctx)
    end

    test "a stale file under a directory a test made a link goes with the link", ctx do
      write(ctx.root, "lib/old/c.ex", "# c\n")
      {:ok, _report} = sync(ctx)
      outside = Path.join(Path.dirname(ctx.sandbox), "outside")
      File.mkdir_p!(outside)
      File.write!(Path.join(outside, "c.ex"), "# kept\n")
      File.rm_rf!(Path.join(ctx.sandbox, "lib/old"))
      :ok = File.ln_s(outside, Path.join(ctx.sandbox, "lib/old"))
      File.rm_rf!(Path.join(ctx.root, "lib/old"))

      assert {:ok, %{deleted: ["lib/old/c.ex"]}} = sync(ctx)
      refute File.exists?(Path.join(ctx.sandbox, "lib/old"))
      assert File.read!(Path.join(outside, "c.ex")) == "# kept\n"
    end

    test "a file that cannot be written raises, naming it", ctx do
      {:ok, _report} = sync(ctx)
      File.rm_rf!(Path.join(ctx.sandbox, "lib"))
      File.write!(Path.join(ctx.sandbox, "lib"), "a file where a directory goes")
      write(ctx.root, "lib/a.ex", "defmodule A do\n  @moduledoc false\nend\n")

      error = assert_raise File.Error, fn -> sync(ctx) end
      assert error.action == "write to"
      assert error.path == Path.join(ctx.sandbox, "lib/a.ex")
      assert error.reason in [:eexist, :enotdir]
    end

    test "a link that cannot be removed raises, naming it, and nothing is written through it",
         ctx do
      {:ok, _report} = sync(ctx)
      {lib, outside} = unremovable_link(ctx)

      error = assert_raise File.Error, fn -> sync(ctx, file_guard: FakeFileGuard) end
      assert error.action == "remove the link"
      assert error.path == lib
      assert error.reason == :eacces
      assert File.ls!(outside) == []
      # The removal went through the sync's own guard: its caller, and the cwd it was given.
      assert [{:rm, [^lib, guard]}] = FakeFileGuard.calls()
      assert guard[:caller] == "the sandbox sync"
      assert guard[:cwd] == ctx.cwd
    end

    test "a manifest the guard refuses is a sandbox error naming the sync", ctx do
      # The working directory is the manifest itself: no guard writes over it.
      cwd = Sync.manifest(ctx.sandbox)

      assert {:error, %Error{category: "sandbox", details: details}} = sync(ctx, cwd: cwd)
      assert details.caller == "the sandbox sync"
      assert details.target == cwd
    end
  end

  describe "restore/4" do
    setup ctx do
      overrides = %{"lib/a.ex" => "defmodule A do\n  # rendered\nend\n"}
      {:ok, _report} = sync(ctx, overrides: overrides)
      %{overrides: overrides}
    end

    test "puts back the files named, in the order named, as the sync made them", ctx do
      File.rm!(Path.join(ctx.sandbox, "lib/a.ex"))
      File.write!(Path.join(ctx.sandbox, "lib/b.ex"), "changed in place\n")
      before = manifest(ctx)

      assert Sync.restore(ctx.root, ctx.sandbox, ["lib/b.ex", "lib/a.ex"],
               overrides: ctx.overrides,
               cwd: ctx.cwd
             ) == {:ok, ["lib/b.ex", "lib/a.ex"]}

      assert sandbox_file(ctx, "lib/a.ex") =~ "# rendered"
      assert sandbox_file(ctx, "lib/b.ex") == "defmodule B do\nend\n"
      assert Map.keys(manifest(ctx)["files"]) == Map.keys(before["files"])
    end

    test "with no overrides, a file comes back from the project", ctx do
      File.rm!(Path.join(ctx.sandbox, "lib/b.ex"))

      assert Sync.restore(ctx.root, ctx.sandbox, ["lib/b.ex"], cwd: ctx.cwd) ==
               {:ok, ["lib/b.ex"]}
    end

    test "leaves out a file the manifest does not name, or whose input is gone", ctx do
      write(ctx.root, "lib/new.ex", "# new\n")
      File.rm!(Path.join(ctx.root, "lib/b.ex"))
      File.rm!(Path.join(ctx.sandbox, "lib/b.ex"))

      assert Sync.restore(ctx.root, ctx.sandbox, ["lib/new.ex", "lib/b.ex"], cwd: ctx.cwd) ==
               {:ok, []}

      refute File.exists?(Path.join(ctx.sandbox, "lib/new.ex"))
      refute File.exists?(Path.join(ctx.sandbox, "lib/b.ex"))
    end

    test "a restore the guard refuses is a sandbox error naming the restore", ctx do
      File.rm!(Path.join(ctx.sandbox, "lib/b.ex"))
      # The working directory inside the sandbox: the guard refuses to write there.
      cwd = Path.join(ctx.sandbox, "lib")

      assert {:error, %Error{category: "sandbox", details: details}} =
               Sync.restore(ctx.root, ctx.sandbox, ["lib/b.ex"], cwd: cwd)

      assert details.caller == "the sandbox restore"
      refute File.exists?(Path.join(ctx.sandbox, "lib/b.ex"))
    end

    test "a link that cannot be removed raises in a restore too", ctx do
      {lib, outside} = unremovable_link(ctx)

      error =
        assert_raise File.Error, fn ->
          Sync.restore(ctx.root, ctx.sandbox, ["lib/b.ex"],
            cwd: ctx.cwd,
            file_guard: FakeFileGuard
          )
        end

      assert {error.action, error.path, error.reason} == {"remove the link", lib, :eacces}
      assert File.ls!(outside) == []
    end

    test "a link the guard refuses to remove stops the restore, nothing written through it",
         ctx do
      outside = Path.join(Path.dirname(ctx.sandbox), "outside")
      File.mkdir_p!(outside)
      lib = Path.join(ctx.sandbox, "lib")
      File.rm_rf!(lib)
      :ok = File.ln_s(outside, lib)

      # The working directory is the link: the guard refuses to remove it.
      assert {:error, %Error{category: "sandbox", details: details}} =
               Sync.restore(ctx.root, ctx.sandbox, ["lib/b.ex"], cwd: lib)

      assert details.caller == "the sandbox restore"
      assert details.target == lib
      assert File.ls!(outside) == []
    end
  end
end
