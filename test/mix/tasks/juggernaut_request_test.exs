defmodule Mix.Tasks.JuggernautRequestTest do
  @moduledoc """
  What `mix juggernaut` hands the engine and writes on an error, unit by unit:
  `request/4`, `report_error/2`, `write_output/2` and `scope/2`. The run tests drive the
  same code end to end.
  """
  use Juggernaut.UnitCase, async: false

  alias Juggernaut.Config
  alias Juggernaut.Engine.Checkout
  alias Juggernaut.Engine.Reuse
  alias Juggernaut.Error
  alias Juggernaut.Plan
  alias Mix.Tasks.Juggernaut, as: RunTask

  @moduletag :tmp

  @scope %{kind: :files, ref: nil, files: ["lib/a.ex"], core: false}

  defp ctx(dir, extra \\ %{}),
    do: Map.merge(%{root: dir, env: %{"A" => "1"}, argv: ["--x"]}, extra)

  describe "request/4" do
    test "maps each option to the engine's key", %{tmp_dir: dir} do
      opts = [
        lane: :release,
        seed: 7,
        workers: 2,
        max_mutants: 9,
        budget: 60_000,
        fail_fast: true,
        strict_ignores: true,
        cache: false,
        force_unlock: true,
        size_ok: true,
        fail_on_empty: true,
        format: :agent
      ]

      ctx =
        ctx(dir, %{
          plan_opts: [git: :g],
          deps_path: "/deps",
          path_deps: ["/shared"],
          worker_opts: [extra: 1],
          verify?: false
        })

      config = struct(Juggernaut.Config, root: dir)

      assert RunTask.request(opts, @scope, config, ctx) == %{
               root: dir,
               env: %{"A" => "1"},
               config: config,
               lane: :release,
               scope: @scope,
               argv: ["--x"],
               seed: 7,
               workers: 2,
               max_mutants: 9,
               budget_ms: 60_000,
               fail_fast: true,
               strict_ignores: true,
               cache: false,
               plan_opts: [git: :g],
               deps_path: "/deps",
               path_deps: ["/shared"],
               worker_opts: [extra: 1],
               verify?: false,
               force_unlock: true,
               size_ok: true,
               fail_on_empty: true
             }
    end

    test "an option not given is nil, for the engine's own default", %{tmp_dir: dir} do
      config = struct(Juggernaut.Config, root: dir)
      request = RunTask.request([lane: :gate, cache: true], @scope, config, ctx(dir))

      for key <-
            [:seed, :workers, :max_mutants, :budget_ms, :fail_fast, :strict_ignores] ++
              [:plan_opts, :worker_opts, :force_unlock, :size_ok, :fail_on_empty],
          do: assert(request[key] == nil, "#{key}")

      assert request.deps_path == Mix.Project.deps_path()
      assert request.path_deps == RunTask.path_deps()
    end

    test "inside the server the request takes its pool and no lock", %{tmp_dir: dir} do
      config = struct(Juggernaut.Config, root: dir)
      request = RunTask.request([lane: :gate], @scope, config, ctx(dir, %{pool: :provider}))
      assert request.pool == :provider
      assert request.lock? == false
      refute Map.has_key?(request, :index_moved_aside)

      # HOL-320: the index the server lost as it started, for its run to tell.
      ctx = ctx(dir, %{pool: :provider, index_moved_aside: "/old/coverage/index.etf"})
      request = RunTask.request([lane: :gate], @scope, config, ctx)
      assert request.index_moved_aside == "/old/coverage/index.etf"
      refute Map.has_key?(request, :index_told)

      told = fn -> :told end

      ctx =
        ctx(dir, %{
          pool: :provider,
          index_moved_aside: "/old/coverage/index.etf",
          index_told: told
        })

      assert RunTask.request([lane: :gate], @scope, config, ctx).index_told == told
    end
  end

  test "path_deps/2: the directories of the dependencies whose SCM is Mix.SCM.Path" do
    # Juggernaut itself is left out (R2-2): its code is in the config fingerprint already.
    scms = %{
      shared: Mix.SCM.Path,
      sibling: Mix.SCM.Path,
      juggernaut: Mix.SCM.Path,
      ecto: Mix.SCM.Git,
      jason: Hex.SCM
    }

    paths = %{
      shared: "/r/shared",
      sibling: "/r/apps/b",
      juggernaut: "/juggernaut",
      ecto: "/r/deps/ecto",
      jason: "/j"
    }

    assert Enum.sort(RunTask.path_deps(scms, paths)) == ["/r/apps/b", "/r/shared"]
    assert RunTask.path_deps(%{}, %{}) == []
  end

  describe "report_error/2" do
    setup do
      Mix.shell(Mix.Shell.Process)
      on_exit(fn -> Mix.shell(Mix.Shell.IO) end)
    end

    test "writes the error to --output in the format asked", %{tmp_dir: dir} do
      path = Path.join(dir, "out.json")
      error = Error.usage("bad flag")
      assert RunTask.report_error([output: path, format: :agent], error) == :ok

      assert %{"kind" => "error", "error" => %{"message" => "bad flag"}} =
               Jason.decode!(File.read!(path))

      refute_received {:mix_shell, :error, _}
    end

    test "without --output, or for an error about that path, writes nothing", %{tmp_dir: dir} do
      path = Path.join(dir, "out.json")
      assert RunTask.report_error([format: :agent], Error.usage("x")) == :ok

      error =
        Error.infrastructure("cannot write", %{category: "filesystem", retry: false, path: path})

      assert RunTask.report_error([output: path, format: :agent], error) == :ok
      refute File.exists?(path)
    end

    test "an --output that cannot be written is a warning on stderr", %{tmp_dir: dir} do
      File.write!(Path.join(dir, "blocker"), "")
      path = Path.join([dir, "blocker", "out.json"])
      assert RunTask.report_error([output: path, format: :human], Error.usage("x")) == :ok
      assert_received {:mix_shell, :error, ["warning: cannot write " <> rest]}
      assert rest == "#{path}: not a directory"
    end
  end

  test "write_output/2 names the path it could not write, as a filesystem error", %{tmp_dir: dir} do
    File.write!(Path.join(dir, "blocker"), "")
    path = Path.join([dir, "blocker", "out.txt"])

    assert {:error, %Error{} = error} = RunTask.write_output(path, fn -> "x" end)
    assert error.message == "cannot write #{path}: not a directory"
    assert {error.type, error.category, error.retry} == {:infrastructure, "filesystem", false}
    assert error.details == %{path: path}
    assert RunTask.write_output(nil, fn -> raise "never rendered" end) == :ok
  end

  describe "clear_output/1" do
    # Emptied and not deleted, so its owner, its mode and its other names stay.
    test "empties the document an earlier run left, in place", %{tmp_dir: dir} do
      path = Path.join(dir, "out.json")
      other_name = Path.join(dir, "kept.json")
      File.write!(path, "a pass")
      File.ln!(path, other_name)
      File.chmod!(path, 0o640)
      before = File.stat!(path)

      assert RunTask.clear_output(path) == :ok

      now = File.stat!(path)
      assert {now.size, now.inode, now.mode} == {0, before.inode, before.mode}
      assert File.read!(other_name) == ""
    end

    test "a path with no file, and no path, are nothing to clear", %{tmp_dir: dir} do
      assert RunTask.clear_output(Path.join(dir, "out.json")) == :ok
      assert RunTask.clear_output(Path.join([dir, "missing", "out.json"])) == :ok
      assert RunTask.clear_output(nil) == :ok
      assert File.ls!(dir) == []
    end

    test "leaves a directory, a symlink with its target, and a device alone", %{tmp_dir: dir} do
      target = Path.join(dir, "target.json")
      link = Path.join(dir, "link.json")
      File.write!(target, "a pass")
      File.ln_s!(target, link)

      for path <- [dir, link, "/dev/null"], do: assert(RunTask.clear_output(path) == :ok)

      assert File.read_link!(link) == target
      assert File.read!(target) == "a pass"
      assert File.exists?("/dev/null")
    end

    # Emptied, it would be an uncommitted change that the run itself made: no cached result
    # could be reused or written, and `--fail-on-empty` would miss a base at HEAD.
    test "a file that git tracks stays, so the checkout is as clean as without --output",
         %{tmp_dir: dir} do
      config = repo(dir, ["report.json", "reports/[a].json"])
      request = %{root: dir, config: config, git: &Checkout.quiet/2, path_deps: []}

      checked = fn ->
        {:ok, plan} = Plan.resolve(config, %{kind: :changed, ref: "main", files: []})
        {plan.base_is_head, Reuse.clean(request, ["test"])}
      end

      assert {true, {:ok, _commit}} = without = checked.()

      for name <- ["report.json", "reports/[a].json"] do
        path = Path.join(dir, name)
        assert RunTask.clear_output(path) == :ok
        assert File.read!(path) == "a pass"
      end

      assert checked.() == without
    end

    test "a file that git does not track is emptied, whatever its name matches", %{tmp_dir: dir} do
      repo(dir, ["a.json"])
      path = Path.join(dir, "[a].json")
      File.write!(path, "a pass")
      assert RunTask.clear_output(path) == :ok
      assert File.read!(path) == ""
    end

    # In a linked worktree git sets GIT_DIR for a hook, so git takes the directory it is asked
    # in for the top of the work tree. The variables here are those of a real hook.
    test "asks about the right file in a hook of a linked worktree", %{tmp_dir: dir} do
      main = Path.join(dir, "main")
      linked = Path.join(dir, "linked")
      repo(main, ["reports/run.json", "other.json"])
      git!(main, ["worktree", "add", "-q", "-b", "linked", linked])
      put_hook_env(linked)
      assert Path.basename(System.fetch_env!("GIT_DIR")) == "linked"

      tracked = Path.join(linked, "reports/run.json")
      assert RunTask.clear_output(tracked) == :ok
      assert File.read!(tracked) == "a pass"

      # A file of that name is tracked at the top, but not here.
      untracked = Path.join(linked, "reports/other.json")
      File.write!(untracked, "a pass")
      assert RunTask.clear_output(untracked) == :ok
      assert File.read!(untracked) == ""
    end

    test "no variable that points git at another repository counts", %{tmp_dir: dir} do
      repo(dir, ["reports/run.json"])
      other = Path.join(dir, "_other")
      File.mkdir_p!(other)
      git!(other, ~w(init -q))
      path = Path.join(dir, "reports/run.json")

      for {name, value} <- [
            {"GIT_DIR", Path.join(other, ".git")},
            {"GIT_WORK_TREE", other},
            {"GIT_INDEX_FILE", Path.join(other, "index")}
          ] do
        put_env(name, value)
        assert RunTask.clear_output(path) == :ok
        assert {name, File.read!(path)} == {name, "a pass"}
        System.delete_env(name)
      end
    end

    @who ["-c", "user.email=t@t", "-c", "user.name=t"]

    # Sets the GIT_ variables that a pre-commit hook of the worktree `dir` gets.
    defp put_hook_env(dir) do
      hooks = Path.join(dir, "_hooks")
      File.mkdir_p!(hooks)
      hook = Path.join(hooks, "pre-commit")
      File.write!(hook, "#!/bin/sh\nenv | grep ^GIT_ > '#{hooks}/env'\n")
      File.chmod!(hook, 0o755)
      commit = ~w(commit -q --allow-empty -m hook)
      git!(dir, @who ++ ["-c", "core.hooksPath=" <> hooks | commit])

      for line <- hooks |> Path.join("env") |> File.read!() |> String.split("\n", trim: true) do
        [name, value] = String.split(line, "=", parts: 2)
        put_env(name, value)
      end
    end

    defp put_env(name, value) do
      before = System.get_env(name)
      on_exit(fn -> System.put_env([{name, before}]) end)
      System.put_env(name, value)
    end

    defp git!(dir, args), do: {:ok, _out} = Checkout.quiet(args, dir)

    defp repo(dir, reports) do
      for name <- ["mix.exs", "lib/a.ex" | reports] do
        path = Path.join(dir, name)
        File.mkdir_p!(Path.dirname(path))
        File.write!(path, if(name in reports, do: "a pass", else: ""))
      end

      for args <- [~w(init -q -b main), ~w(add .), @who ++ ~w(commit -q -m init)],
          do: git!(dir, args)

      {:ok, config} = Config.load(dir, %{})
      config
    end

    # Read-only to everybody in a container, root included (a read-only mount).
    test "a file that cannot be emptied is the error the write would give" do
      path = "/proc/sys/kernel/ostype"
      assert {:error, %Error{} = error} = RunTask.clear_output(path)
      assert error.message =~ "cannot write #{path}: "
      assert {error.type, error.category, error.retry} == {:infrastructure, "filesystem", false}
      assert error.details == %{path: path}
    end
  end

  test "scope/2: --since with no files is the changed clauses of every path" do
    assert RunTask.scope([since: "v1"], []) ==
             {:ok, %{kind: :since, ref: "v1", files: [], core: false}}

    assert RunTask.scope([since: "v1", core: true], ["lib/a.ex"]) ==
             {:ok, %{kind: :since, ref: "v1", files: ["lib/a.ex"], core: true}}
  end

  test "lane_scope/3: the inner lane's default scope is the changed clauses since base" do
    config = struct(Juggernaut.Config, base: "main")
    changed = %{kind: :changed, ref: nil, files: [], core: false}

    assert RunTask.lane_scope(changed, [lane: :inner], config) == %{
             changed
             | kind: :since,
               ref: "main"
           }

    assert RunTask.lane_scope(changed, [lane: :inner, changed: true], config) == changed
    assert RunTask.lane_scope(changed, [lane: :gate], config) == changed
    since = %{changed | kind: :since, ref: "v1"}
    assert RunTask.lane_scope(since, [lane: :inner], config) == since
  end
end
