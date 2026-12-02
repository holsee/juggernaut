defmodule Juggernaut.SandboxTest do
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Sandbox
  alias Juggernaut.Sandbox.MixExs
  alias Juggernaut.Sandbox.Sync
  alias Juggernaut.Schemata
  alias Juggernaut.Schemata.Compile

  @moduletag :tmp

  setup %{tmp_dir: dir} do
    # Every test here mirrors dependencies beside its own sandbox. A mutant of deps_dir/1
    # that names another place ("" is the working directory: a mutation worker's is the
    # sandbox it boots from, HOL-157) fails here, before any test syncs into it.
    assert Sandbox.deps_dir(Path.join(dir, "sandbox")) == Path.join(dir, "sandbox_deps")
    root = Path.join(dir, "project")

    write(
      root,
      "mix.exs",
      ~s|defmodule P.MixProject do\n  def project, do: [deps: [{:j, path: "../j"}]]\nend\n|
    )

    write(root, "lib/a.ex", "defmodule A do\nend\n")
    write(root, "lib/b/c.ex", "defmodule B.C do\nend\n")
    write(root, "test/a_test.exs", "# a test\n")
    write(root, "lib/deps/kept.ex", "# a directory named deps is skipped\n")
    write(root, "test/fixtures/x/_build/junk.ex", "# a _build directory is skipped\n")
    %{root: root, sandbox: Path.join(dir, "sandbox")}
  end

  defp write(root, rel, content) do
    path = Path.join(root, rel)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
  end

  defp mode(path), do: Bitwise.band(File.stat!(path).mode, 0o7777)

  defp tree(dir) do
    for path <- Path.wildcard(Path.join(dir, "**/*"), match_dot: true),
        File.regular?(path),
        into: %{},
        do: {Path.relative_to(path, dir), File.read!(path)}
  end

  test "the first sync copies every input and rewrites relative path dependencies",
       %{root: root, sandbox: sandbox} do
    assert {:ok, report} = Sandbox.sync(root, sandbox: sandbox)

    assert report.written == ~w(lib/a.ex lib/b/c.ex mix.exs test/a_test.exs)
    assert report.deleted == []
    assert report.kept == 0
    assert File.read!(Path.join(sandbox, "lib/b/c.ex")) == "defmodule B.C do\nend\n"
    refute File.exists?(Path.join(sandbox, "lib/deps/kept.ex"))
    refute File.exists?(Path.join(sandbox, "test/fixtures/x/_build/junk.ex"))

    assert File.read!(Path.join(sandbox, "mix.exs")) =~
             ~s|path: #{inspect(Path.expand("../j", root))}|
  end

  test "a second sync writes only changed content and deletes removed inputs",
       %{root: root, sandbox: sandbox} do
    {:ok, _first} = Sandbox.sync(root, sandbox: sandbox)
    assert {:ok, %{written: [], deleted: [], kept: 4}} = Sandbox.sync(root, sandbox: sandbox)

    write(root, "lib/a.ex", "defmodule A do\n  def f, do: 1\nend\n")
    # A new mtime with the same content is not a change.
    File.touch!(Path.join(root, "lib/b/c.ex"), System.os_time(:second) + 5)
    File.rm!(Path.join(root, "test/a_test.exs"))

    assert {:ok, report} = Sandbox.sync(root, sandbox: sandbox)
    assert report.written == ["lib/a.ex"]
    assert report.deleted == ["test/a_test.exs"]
    refute File.exists?(Path.join(sandbox, "test/a_test.exs"))
    assert File.read!(Path.join(sandbox, "lib/a.ex")) =~ "def f, do: 1"
  end

  test "an override replaces a file's content until it is dropped",
       %{root: root, sandbox: sandbox} do
    overrides = %{"lib/a.ex" => "defmodule A do\n  # metamutant\nend\n"}
    {:ok, _first} = Sandbox.sync(root, sandbox: sandbox, overrides: overrides)
    assert File.read!(Path.join(sandbox, "lib/a.ex")) =~ "# metamutant"

    assert {:ok, %{written: []}} = Sandbox.sync(root, sandbox: sandbox, overrides: overrides)
    assert {:ok, %{written: ["lib/a.ex"]}} = Sandbox.sync(root, sandbox: sandbox)
    assert File.read!(Path.join(sandbox, "lib/a.ex")) == "defmodule A do\nend\n"
  end

  test "a same-size rewrite still moves the sandbox file's mtime", %{root: root, sandbox: sandbox} do
    overrides = %{"lib/a.ex" => "defmodule A do def f, do: 18 end\n"}
    {:ok, _first} = Sandbox.sync(root, sandbox: sandbox, overrides: overrides)
    target = Path.join(sandbox, "lib/a.ex")
    {:ok, %{mtime: first}} = File.stat(target, time: :posix)

    overrides = %{"lib/a.ex" => "defmodule A do def f, do: 21 end\n"}
    {:ok, %{written: ["lib/a.ex"]}} = Sandbox.sync(root, sandbox: sandbox, overrides: overrides)
    {:ok, %{mtime: second}} = File.stat(target, time: :posix)

    assert second != first
    assert File.read!(target) =~ "21"
  end

  test "a sandbox file lost since the last sync is written again", %{root: root, sandbox: sandbox} do
    {:ok, _first} = Sandbox.sync(root, sandbox: sandbox)
    File.rm!(Path.join(sandbox, "lib/a.ex"))
    assert {:ok, %{written: ["lib/a.ex"]}} = Sandbox.sync(root, sandbox: sandbox)
  end

  test "an unreadable or other-format manifest starts again", %{root: root, sandbox: sandbox} do
    {:ok, _first} = Sandbox.sync(root, sandbox: sandbox)
    File.write!(Sync.manifest(sandbox), ~s({"format": 99, "files": {}}))
    assert {:ok, %{written: [], kept: 4}} = Sandbox.sync(root, sandbox: sandbox)
    File.write!(Sync.manifest(sandbox), "not json")
    assert {:ok, %{written: [], kept: 4}} = Sandbox.sync(root, sandbox: sandbox)
  end

  test "the project's tree is never written", %{root: root, sandbox: sandbox} do
    before = tree(root)
    overrides = %{"lib/a.ex" => "defmodule A do\n  # metamutant\nend\n"}
    {:ok, _first} = Sandbox.sync(root, sandbox: sandbox, overrides: overrides)
    {:ok, _second} = Sandbox.sync(root, sandbox: sandbox)
    assert tree(root) == before
  end

  test "a sandbox inside the sources, at the root or above it is refused", %{root: root} do
    # Under the root but not below a skipped directory, every sync would mirror the last
    # sandbox (an untracked directory git lists) into itself; `_build` itself is refused
    # because its manifest and deps mirror are its siblings.
    bad = ~w(lib/sandbox jgsb _build docs/sb) |> Enum.map(&Path.join(root, &1))

    for bad <- [root, Path.dirname(root) | bad] do
      assert {:error, %Juggernaut.Error{type: :usage, message: message}} =
               Sandbox.sync(root, sandbox: bad)

      assert message =~ "outside the mirrored sources"
    end
  end

  test "a sandbox below a skipped directory of the project is accepted and never nests",
       %{root: root} do
    sandbox = Path.join(root, "_build/juggernaut/sandbox")
    git = fn _args, _dir -> {:ok, "lib/a.ex\0_build/juggernaut/sandbox/lib/a.ex\0"} end

    for _sync <- 1..3, do: assert({:ok, _report} = Sandbox.sync(root, sandbox: sandbox, git: git))

    assert tree(sandbox) |> Map.keys() |> Enum.reject(&String.starts_with?(&1, "_build/")) ==
             ~w(lib/a.ex lib/b/c.ex mix.exs test/a_test.exs)
  end

  test "permission bits are mirrored, and a change of mode alone is mirrored too",
       %{root: root, sandbox: sandbox} do
    script = "test/support/fake_tool"
    write(root, script, "#!/bin/sh\necho ran\n")
    File.chmod!(Path.join(root, script), 0o755)
    target = Path.join(sandbox, script)

    {:ok, _first} = Sandbox.sync(root, sandbox: sandbox)
    assert mode(target) == 0o755
    assert {"ran\n", 0} = System.cmd(target, [])

    # A chmod alone in the project, and one a test made in the sandbox.
    File.chmod!(Path.join(root, script), 0o644)
    assert {:ok, %{written: []}} = Sandbox.sync(root, sandbox: sandbox)
    assert mode(target) == 0o644
    File.chmod!(target, 0o600)
    assert {:ok, %{written: []}} = Sandbox.sync(root, sandbox: sandbox)
    assert mode(target) == 0o644

    # Dependencies keep theirs too (build scripts under priv).
    deps = Path.join(root, "deps")
    write(deps, "a/priv/build.sh", "#!/bin/sh\n")
    File.chmod!(Path.join(deps, "a/priv/build.sh"), 0o750)
    {:ok, _deps} = Sandbox.sync_deps(deps, sandbox)
    assert mode(Path.join(Sandbox.deps_dir(sandbox), "a/priv/build.sh")) == 0o750
  end

  test "files git lists for the project are mirrored, build directories excepted",
       %{root: root, sandbox: sandbox} do
    write(root, "personas/chief.md", "# chief\n")
    write(root, "docs/notes.md", "# notes\n")
    parent = self()

    git = fn args, dir ->
      send(parent, {:git, args, dir})
      {:ok, "personas/chief.md\0docs/notes.md\0deps/x/mix.exs\0gone.txt\0"}
    end

    assert {:ok, report} = Sandbox.sync(root, sandbox: sandbox, git: git)
    assert "personas/chief.md" in report.written
    assert "docs/notes.md" in report.written
    refute File.exists?(Path.join(sandbox, "deps/x/mix.exs"))
    refute File.exists?(Path.join(sandbox, "gone.txt"))

    assert_received {:git, ["ls-files", "-z", "--cached", "--others", "--exclude-standard"],
                     ^root}
  end

  test "a project in no repository mirrors only its fixed inputs" do
    root = Juggernaut.TestPaths.unique_tmp("jg-sandbox-no-repo")
    sandbox = root <> "-sandbox"
    on_exit(fn -> Enum.each([root, sandbox], &File.rm_rf!/1) end)
    write(root, "mix.exs", "defmodule P.MixProject, do: nil
")
    write(root, "lib/a.ex", "defmodule A, do: nil
")
    write(root, "personas/chief.md", "# chief
")

    no_repo = fn _args, _dir -> {:error, "fatal: not a git repository"} end
    assert {:ok, report} = Sandbox.sync(root, sandbox: sandbox, git: no_repo)
    assert Enum.sort(report.written) == ["lib/a.ex", "mix.exs"]
  end

  test "a project in a repository git cannot read is an error naming git, not a partial " <>
         "mirror",
       %{root: root, sandbox: sandbox} do
    # A worktree whose gitdir is not mounted: `.git` is there, git fails on it.
    write(root, ".git", "gitdir: /elsewhere/.git/worktrees/project
")

    broken = fn _args, _dir ->
      {:error, "fatal: not a git repository: /elsewhere/.git/worktrees/project"}
    end

    assert {:error, %Juggernaut.Error{type: :infrastructure, message: message}} =
             Sandbox.sync(root, sandbox: sandbox, git: broken)

    assert message =~ "git cannot list the files of #{root}"
    assert message =~ "not a git repository: /elsewhere"
    assert message =~ "files the app reads at run time"
    refute File.exists?(sandbox)
  end

  test "a sandbox file changed while its input stayed the same is restored",
       %{root: root, sandbox: sandbox} do
    {:ok, _first} = Sandbox.sync(root, sandbox: sandbox)
    target = Path.join(sandbox, "test/a_test.exs")
    {:ok, %{mtime: synced}} = File.stat(target, time: :posix)
    # Same size, a different mtime: as a test writing its own fixture would leave it.
    File.write!(target, "# b test\n")
    File.touch!(target, synced + 7)

    assert {:ok, %{written: ["test/a_test.exs"], kept: 3}} = Sandbox.sync(root, sandbox: sandbox)
    assert File.read!(target) == "# a test\n"
    assert {:ok, %{written: [], kept: 4}} = Sandbox.sync(root, sandbox: sandbox)
  end

  test "sandbox files with no input are deleted, with or without the manifest",
       %{root: root, sandbox: sandbox} do
    {:ok, _first} = Sandbox.sync(root, sandbox: sandbox)
    File.rm!(Sync.manifest(sandbox))
    File.rm!(Path.join(root, "test/a_test.exs"))
    # A file a test or a mutant wrote under the sandbox; the build directory is left alone.
    write(sandbox, "tmp/written_by_a_test.txt", "x")
    write(sandbox, "_build/test/kept.beam", "beam")

    assert {:ok, report} = Sandbox.sync(root, sandbox: sandbox)
    assert report.deleted == ["test/a_test.exs", "tmp/written_by_a_test.txt"]
    assert report.written == []
    refute File.exists?(Path.join(sandbox, "test/a_test.exs"))
    assert File.exists?(Path.join(sandbox, "_build/test/kept.beam"))
  end

  test "a link to a file is mirrored as the file, a link to a directory is not",
       %{root: root, sandbox: sandbox} do
    :ok = File.ln_s(Path.join(root, "lib/a.ex"), Path.join(root, "lib/linked.ex"))
    :ok = File.ln_s(Path.join(root, "lib/b"), Path.join(root, "lib/linked_dir"))
    :ok = File.ln_s(Path.join(root, "lib/missing.ex"), Path.join(root, "lib/dangling.ex"))

    assert {:ok, report} = Sandbox.sync(root, sandbox: sandbox)
    assert "lib/linked.ex" in report.written
    refute Enum.any?(report.written, &String.starts_with?(&1, "lib/linked_dir"))
    refute "lib/dangling.ex" in report.written
    assert File.read!(Path.join(sandbox, "lib/linked.ex")) == "defmodule A do\nend\n"
    assert {:ok, %{type: :regular}} = File.lstat(Path.join(sandbox, "lib/linked.ex"))
  end

  test "dependencies are mirrored next to the sandbox; the project's are only read",
       %{root: root, sandbox: sandbox} do
    deps = Path.join(root, "deps")
    write(deps, "a/mix.exs", "# a\n")
    write(deps, "a/.hex", "hex metadata")
    write(deps, "a/.git/HEAD", "ref: main\n")
    write(deps, "a/_build/junk", "junk")
    write(deps, "b/lib/b.ex", "# b\n")
    write(deps, "loose.txt", "not a dependency")
    before = tree(deps)

    mirror = Sandbox.deps_dir(sandbox)
    assert mirror == Path.expand(sandbox) <> "_deps"
    assert {:ok, report} = Sandbox.sync_deps(deps, sandbox)
    assert report.written == ~w(a/.git/HEAD a/.hex a/mix.exs b/lib/b.ex)
    assert tree(mirror) == Map.drop(before, ["a/_build/junk", "loose.txt"])

    # A dependency's compile output in its own directory stays; a removed file goes.
    write(mirror, "a/priv/templates/copied.eex", "copied while compiling")
    File.rm!(Path.join(deps, "b/lib/b.ex"))
    assert {:ok, %{deleted: ["b/lib/b.ex"], written: []}} = Sandbox.sync_deps(deps, sandbox)
    assert File.exists?(Path.join(mirror, "a/priv/templates/copied.eex"))
    assert tree(deps) == Map.delete(before, "b/lib/b.ex")

    assert {:ok, %{written: [], deleted: []}} =
             Sandbox.sync_deps(Path.join(root, "no_deps"), Path.join(root, "../other"))
  end

  test "unknown options are refused, not ignored", %{root: root, sandbox: sandbox} do
    assert_raise NimbleOptions.ValidationError, ~r/unknown options \[:sandbx\]/, fn ->
      Sandbox.sync(root, sandbx: sandbox)
    end

    assert_raise NimbleOptions.ValidationError, ~r/unknown options \[:dep_path\]/, fn ->
      Schemata.build(root, [], dep_path: "/deps")
    end

    assert_raise NimbleOptions.ValidationError, ~r/unknown options \[:deps\]/, fn ->
      Compile.run(sandbox, deps: "/deps")
    end
  end

  test "dir/1, dirs/1 and files/0 name the default mirror" do
    assert Sandbox.dir("/p") == "/p/_build/juggernaut/sandbox"
    assert Sandbox.dirs(["lib", "gates"]) == ~w(lib test config priv gates)
    assert Sandbox.files() == ~w(mix.exs mix.lock .formatter.exs)
  end

  test "a build of an older format is removed once, then kept", %{sandbox: sandbox} do
    build = Path.join(sandbox, "_build")
    beam = Path.join(build, "test/lib/app/ebin/Elixir.App.beam")
    File.mkdir_p!(Path.dirname(beam))
    File.write!(beam, "compiled without the config")

    assert Sandbox.ensure_build_format(sandbox) == :rebuilt
    refute File.exists?(beam)
    assert File.read!(Path.join(build, "juggernaut.build")) == "2"

    File.mkdir_p!(Path.dirname(beam))
    File.write!(beam, "compiled with the config")
    assert Sandbox.ensure_build_format(sandbox) == :ok
    assert File.read!(beam) == "compiled with the config"

    File.write!(Path.join(build, "juggernaut.build"), "1")
    assert Sandbox.ensure_build_format(sandbox) == :rebuilt
    refute File.exists?(beam)
  end

  describe "MixExs.rewrite/2" do
    test "expands relative literal paths only" do
      source = ~S"""
      defp deps do
        [{:a, path: "../a"}, {:b, path: "/abs/b"}, {:c, path: Path.join("x", "y")}, {:d, "~> 1.0"}]
      end
      """

      rewritten = MixExs.rewrite(source, "/root/p")
      assert rewritten =~ ~s|{:a, path: "/root/a"}|
      assert rewritten =~ ~s|{:b, path: "/abs/b"}|
      assert rewritten =~ ~s|{:c, path: Path.join("x", "y")}|
      assert rewritten =~ ~s|{:d, "~> 1.0"}|
    end

    test "leaves a file that does not parse as it is" do
      assert MixExs.rewrite("defmodule (", "/r") == "defmodule ("
    end
  end

  describe "the files git lists (HOL-145)" do
    defp git!(root, args) do
      {_out, 0} = System.cmd("git", args, cd: root, stderr_to_stdout: true)
      :ok
    end

    test "in a repository, git's own listing brings tracked and untracked files along",
         %{root: root, sandbox: sandbox} do
      git!(root, ["init", "--quiet"])
      write(root, "personas/chief.md", "# chief\n")
      write(root, "notes/ignored.txt", "ignored\n")
      write(root, ".gitignore", "notes/\n")
      git!(root, ["add", "personas/chief.md"])

      assert {:ok, report} = Sandbox.sync(root, sandbox: sandbox)
      assert "personas/chief.md" in report.written
      assert ".gitignore" in report.written
      refute Enum.any?(report.written, &String.starts_with?(&1, "notes/"))
    end

    test "outside any repository only the fixed inputs and directories are mirrored",
         %{root: root, sandbox: sandbox} do
      write(root, "personas/chief.md", "# chief\n")

      assert {:ok, report} = Sandbox.sync(root, sandbox: sandbox)
      refute "personas/chief.md" in report.written
      assert "mix.exs" in report.written
    end

    test "build, dependency and git directories are never mirrored from the listing",
         %{root: root, sandbox: sandbox} do
      for rel <-
            ~w(deps/x/mix.exs _build/test/x.beam .git/HEAD node_modules/x/a.js lib/.elixir_ls/x),
          do: write(root, rel, "x\n")

      listed =
        ~w(deps/x/mix.exs _build/test/x.beam .git/HEAD node_modules/x/a.js lib/.elixir_ls/x)

      git = fn _args, _dir -> {:ok, Enum.join(listed, <<0>>) <> <<0>>} end

      assert {:ok, report} = Sandbox.sync(root, sandbox: sandbox, git: git)
      assert Enum.filter(report.written, &(&1 in listed)) == []
    end

    test "the sandbox is the project's own mirror unless given", %{root: root} do
      no_repo = fn _args, _dir -> {:error, "fatal: not a git repository"} end

      assert {:ok, _report} = Sandbox.sync(root, git: no_repo)
      assert File.read!(Path.join(Sandbox.dir(root), "lib/a.ex")) == "defmodule A do\nend\n"
    end

    test "a repository git cannot read is a sandbox error with the root and the fix",
         %{root: root, sandbox: sandbox} do
      write(root, ".git", "gitdir: /elsewhere\n")
      broken = fn _args, _dir -> {:error, "fatal: no"} end

      assert {:error, error} = Sandbox.sync(root, sandbox: sandbox, git: broken)

      assert error.message ==
               "git cannot list the files of #{root}, which has a .git (fatal: no); " <>
                 "the sandbox would miss files the app reads at run time. Make git work " <>
                 "there (for a worktree, its gitdir must be reachable)"

      assert {error.category, error.retry} == {"sandbox", false}
      assert error.details == %{phase: "compile", root: root}
    end
  end

  describe "integrity/2 (HOL-157, HOL-162)" do
    setup %{root: root, sandbox: sandbox} do
      write(root, "mix.lock", "%{}\n")
      write(root, "config/config.exs", "import Config\n")
      write(root, "test/test_helper.exs", "ExUnit.start()\n")
      write(root, "test/support/case.ex", "# support\n")
      write(root, "test/tmp/.gitkeep", "")
      {:ok, _report} = Sandbox.sync(root, sandbox: sandbox)
      assert Sandbox.keep_dir(sandbox) == sandbox <> "_keep"
      :ok
    end

    test "names the boot files a job removed, and puts them back as they were",
         %{sandbox: sandbox} do
      check = Sandbox.integrity(sandbox)
      assert check.() == :ok
      lib = Path.join(sandbox, "lib/b/c.ex")
      mtime = File.stat!(lib, time: :posix).mtime

      File.rm!(Path.join(sandbox, "mix.exs"))
      File.rm_rf!(Path.join(sandbox, "lib/b"))
      assert check.() == {:lost, ["lib/b/c.ex", "mix.exs"], []}

      # The same content and mtime, so Mix sees nothing changed.
      assert File.read!(lib) == "defmodule B.C do\nend\n"
      assert File.stat!(lib, time: :posix).mtime == mtime
      assert File.read!(Path.join(sandbox, "mix.exs")) =~ "P.MixProject"
      assert check.() == :ok
    end

    test "every boot file counts: mix.exs, mix.lock, config, sources, helper and support",
         %{sandbox: sandbox} do
      check = Sandbox.integrity(sandbox, paths: ["lib"], test_paths: ["test"])

      boot =
        ~w(config/config.exs lib/a.ex mix.exs mix.lock test/support/case.ex test/test_helper.exs)

      Enum.each(boot, &File.rm!(Path.join(sandbox, &1)))
      assert check.() == {:lost, boot, []}
    end

    test "puts back any other file quietly: a test may tidy its own (the .gitkeep case)",
         %{sandbox: sandbox} do
      check = Sandbox.integrity(sandbox)
      File.rm_rf!(Path.join(sandbox, "test/tmp"))
      File.rm!(Path.join(sandbox, "test/a_test.exs"))
      assert check.() == {:restored, ["test/a_test.exs", "test/tmp/.gitkeep"]}
      assert File.exists?(Path.join(sandbox, "test/tmp/.gitkeep"))
      assert check.() == :ok
    end

    test "a file already gone when the jobs start is no one's loss (cleaned by the probe)",
         %{sandbox: sandbox} do
      File.rm!(Path.join(sandbox, "test/tmp/.gitkeep"))
      File.rm!(Path.join(sandbox, "lib/a.ex"))
      check = Sandbox.integrity(sandbox)
      assert check.() == :ok
      refute File.exists?(Path.join(sandbox, "lib/a.ex"))
    end

    test "a file that cannot be put back is named", %{sandbox: sandbox} do
      check = Sandbox.integrity(sandbox)
      File.rm_rf!(Sandbox.keep_dir(sandbox))
      File.rm!(Path.join(sandbox, "mix.exs"))
      assert check.() == {:lost, ["mix.exs"], ["mix.exs"]}
    end

    test "the configured paths and test paths are the boot files", %{sandbox: sandbox} do
      assert Sandbox.boot_file?("src/x.ex", ["src"], ["spec"])
      assert Sandbox.boot_file?("spec/test_helper.exs", ["src"], ["spec/"])
      assert Sandbox.boot_file?("spec/support/s.ex", ["src"], ["spec"])
      refute Sandbox.boot_file?("lib/x.ex", ["src"], ["spec"])
      refute Sandbox.boot_file?("test/test_helper.exs", ["src"], ["spec"])
      refute Sandbox.boot_file?("spec/a_test.exs", ["src"], ["spec"])
      refute Sandbox.boot_file?("configs/x.exs", ["src"], ["spec"])
      refute Sandbox.boot_file?("mix.exs.bak", ["src"], ["spec"])
      assert sandbox != ""
    end

    test "where no link can be made, a copy with the same content and mtime", %{tmp_dir: dir} do
      from = Path.join(dir, "kept.ex")
      to = Path.join(dir, "back/kept.ex")
      File.write!(from, "kept\n")
      File.touch!(from, 1_000_000_000)
      # A file in the way: the link fails (eexist), the copy replaces it.
      File.mkdir_p!(Path.dirname(to))
      File.write!(to, "in the way\n")

      assert Sandbox.put(from, to)
      assert File.read!(to) == "kept\n"
      assert File.stat!(to, time: :posix).mtime == 1_000_000_000
      refute File.stat!(to).inode == File.stat!(from).inode

      refute Sandbox.put(Path.join(dir, "missing.ex"), Path.join(dir, "back/missing.ex"))
      refute Sandbox.put(from, Path.join(from, "under_a_file"))
    end

    test "a sandbox never synced has nothing to lose", %{tmp_dir: dir} do
      sandbox = Path.join(dir, "never")
      assert Sync.files(sandbox) == []
      assert Sandbox.integrity(sandbox).() == :ok
    end
  end

  describe "the working directory (HOL-157)" do
    # It syncs toward the real working directory, which in a mutation worker is the sandbox
    # every worker boots from: a mutant of the guard would let it empty that sandbox, so the
    # self-run leaves it out (:harness); the next test covers the guard there.
    @tag :harness
    test "a deps mirror at \"\" is the working directory: the sync is refused and nothing goes",
         %{root: root} do
      # What sync_deps/2 did under the mutant `deps_dir/1 -> ""`: in a mutation worker the
      # working directory is the sandbox it boots from, whose manifest named every file
      # this sync then deleted.
      write(root, "deps/a/mix.exs", "# a\n")
      cwd = File.cwd!()
      before = File.ls!(cwd)

      for target <- ["", ".", cwd, Path.dirname(cwd)] do
        assert {:error, error} =
                 Sync.run(Path.join(root, "deps"), target, dirs: ["a"], prune: false)

        assert error.type == :infrastructure
        assert {error.category, error.retry} == {"sandbox", false}

        assert error.message ==
                 "refusing to sync into #{Path.expand(target)}: it holds this VM's working " <>
                   "directory, #{cwd}, which a sync would empty"
      end

      assert File.ls!(cwd) == before
      refute File.exists?(Path.join(cwd, "a/mix.exs"))
    end

    test "the guard is against the working directory it is given", %{
      root: root,
      tmp_dir: dir
    } do
      write(root, "deps/a/mix.exs", "# a\n")
      cwd = Path.join(dir, "work/app")
      write(cwd, "keep.txt", "mine\n")

      for target <- [cwd, Path.dirname(cwd)] do
        assert {:error, error} =
                 Sync.run(Path.join(root, "deps"), target, dirs: ["a"], prune: false, cwd: cwd)

        assert error.message ==
                 "refusing to sync into #{target}: it holds this VM's working directory, " <>
                   "#{cwd}, which a sync would empty"

        assert {error.category, error.retry} == {"sandbox", false}
        assert error.details == %{}
      end

      assert File.ls!(cwd) == ["keep.txt"]
      beside = Path.join(dir, "work/app2")

      assert {:ok, _report} =
               Sync.run(Path.join(root, "deps"), beside, dirs: ["a"], prune: false, cwd: cwd)

      assert File.exists?(Path.join(beside, "a/mix.exs"))
    end

    test "a sandbox away from the working directory syncs as before", %{
      root: root,
      sandbox: sandbox
    } do
      assert {:ok, _report} = Sandbox.sync(root, sandbox: sandbox)
      assert File.exists?(Path.join(sandbox, "mix.exs"))
    end
  end
end
