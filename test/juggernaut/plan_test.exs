defmodule Juggernaut.PlanTest do
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Cache.Footprint
  alias Juggernaut.Config
  alias Juggernaut.Coverage.Index
  alias Juggernaut.Error
  alias Juggernaut.Plan
  alias Juggernaut.Plan.Git
  alias Juggernaut.Store
  alias Juggernaut.Store.Layout

  @moduletag :tmp

  @a """
  defmodule A do
    def f(x), do: x + 1

    def g(x) do
      x * 2
    end
  end
  """

  defp project(dir, files, config \\ nil) do
    File.write!(Path.join(dir, "mix.lock"), "%{}\n")
    if config, do: File.write!(Path.join(dir, ".juggernaut.exs"), config)

    for {path, source} <- files do
      File.mkdir_p!(Path.dirname(Path.join(dir, path)))
      File.write!(Path.join(dir, path), source)
    end

    {:ok, config} = Config.load(dir, %{})
    config
  end

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", args, cd: dir, stderr_to_stdout: true)
    out
  end

  defp repo(dir, files) do
    config = project(dir, files)
    git!(dir, ["init", "-q", "-b", "main"])
    git!(dir, ["-c", "user.email=t@t", "-c", "user.name=t", "add", "."])
    git!(dir, ["-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "-m", "init"])
    config
  end

  defp paths(plan), do: Enum.map(plan.files, & &1.path)

  describe "resolve/3 without git" do
    test "--full lists every .ex file under paths, less exclude", %{tmp_dir: dir} do
      config =
        project(
          dir,
          [{"lib/a.ex", @a}, {"lib/b/c.ex", @a}, {"lib/skip.ex", @a}, {"lib/d.exs", ""}],
          ~S|[exclude: ["lib/skip.ex"]]|
        )

      assert {:ok, plan} = Plan.resolve(config, %{kind: :full, ref: nil, files: []})
      assert paths(plan) == ["lib/a.ex", "lib/b/c.ex"]
      assert Enum.all?(plan.files, &(&1.lines == :all))
    end

    test "--files expands globs and refuses a name that matches nothing", %{tmp_dir: dir} do
      config = project(dir, [{"lib/a.ex", @a}, {"lib/b/c.ex", @a}])

      assert {:ok, plan} =
               Plan.resolve(config, %{kind: :files, ref: nil, files: ["lib/b/*.ex", "lib/a.ex"]})

      assert paths(plan) == ["lib/a.ex", "lib/b/c.ex"]

      assert {:error, %Error{type: :usage, message: message}} =
               Plan.resolve(config, %{kind: :files, ref: nil, files: ["lib/none.ex"]})

      assert message =~ "lib/none.ex"
    end

    test "--files plans each file once, sorted, and source files only",
         %{tmp_dir: dir} do
      config = project(dir, [{"lib/a.ex", @a}, {"lib/b.ex", @a}, {"lib/c.exs", ""}])
      File.mkdir_p!(Path.join(dir, "lib/dir.ex"))
      resolve = &Plan.resolve(config, %{kind: :files, ref: nil, files: &1})

      assert {:ok, plan} = resolve.(["lib/b.ex", "lib/a.ex", "lib/*.ex"])
      assert paths(plan) == ["lib/a.ex", "lib/b.ex"]

      for name <- ["lib/c.exs", "lib/dir.ex"] do
        assert {:error, %Error{type: :usage, details: %{file: ^name}}} = resolve.([name])
      end
    end

    test "a file under two of paths is planned once", %{tmp_dir: dir} do
      config = project(dir, [{"lib/a/b.ex", @a}], ~S|[paths: ["lib", "lib/a"]]|)
      assert {:ok, plan} = Plan.resolve(config, %{kind: :full, ref: nil, files: []})
      assert paths(plan) == ["lib/a/b.ex"]
    end

    test "a git failure is a usage error that says how to run without git", %{tmp_dir: dir} do
      config = project(dir, [{"lib/a.ex", @a}])
      no_git = fn _args, _root -> {:error, "git is not installed"} end

      for kind <- [:changed, :since] do
        assert {:error, %Error{type: :usage, message: message}} =
                 Plan.resolve(config, %{kind: kind, ref: "main", files: []}, git: no_git)

        assert message =~ "git is not installed"
        assert message =~ "--files"
      end
    end
  end

  describe "resolve/3 with git" do
    test "--changed: changed, uncommitted and untracked files under paths, whole", %{tmp_dir: dir} do
      config =
        repo(dir, [{"lib/a.ex", @a}, {"lib/b.ex", @a}, {"lib/c.ex", @a}, {"test/x_test.exs", ""}])

      git!(dir, ["checkout", "-q", "-b", "work"])
      File.write!(Path.join(dir, "lib/a.ex"), String.replace(@a, "x + 1", "x + 2"))
      git!(dir, ["-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "-am", "a"])
      File.write!(Path.join(dir, "lib/b.ex"), String.replace(@a, "x * 2", "x * 3"))
      File.write!(Path.join(dir, "lib/new.ex"), @a)
      File.write!(Path.join(dir, "test/x_test.exs"), "changed")

      assert {:ok, plan} = Plan.resolve(config, %{kind: :changed, ref: nil, files: []})
      assert paths(plan) == ["lib/a.ex", "lib/b.ex", "lib/new.ex"]
      assert plan.scope.ref == "main"
    end

    test "--changed adds the functions a changed or deleted test covered when last probed",
         %{tmp_dir: dir} do
      config =
        repo(dir, [
          {"lib/a.ex", @a},
          {"lib/b.ex", @a},
          {"lib/c.ex", @a},
          {"lib/skip.ex", @a},
          {"lib/whole.ex", @a},
          {"test/a_test.exs", "a"},
          {"test/b_test.exs", "b"},
          {"test/gone_test.exs", "gone"},
          {"test/old_test.exs", "old"},
          {"test/same_test.exs", "same"},
          {"test/support/helper.ex", "h"},
          {".juggernaut.exs", ~S|[exclude: ["lib/skip.ex"]]|}
        ])

      index = %Index{
        files: %{
          # g/1 of lib/a.ex, and f/1 of an excluded file, which stays out.
          "test/a_test.exs" => %{
            hash: Index.content_hash("a"),
            hit_functions: %{"lib/a.ex" => ["Elixir.A|g/1"], "lib/skip.ex" => ["Elixir.A|f/1"]}
          },
          "test/gone_test.exs" => %{
            hash: Index.content_hash("gone"),
            hit_functions: %{"lib/c.ex" => ["Elixir.A|f/1"]}
          },
          # A record from before functions were kept: its sources whole.
          "test/old_test.exs" => %{
            hash: Index.content_hash("old"),
            hit_sources: ["lib/whole.ex"]
          },
          "test/same_test.exs" => %{
            hash: Index.content_hash("same"),
            hit_functions: %{"lib/a.ex" => ["Elixir.A|f/1"]}
          }
        }
      }

      # A whole run probed each, with every test.
      mark = %{tests: :every_test, sources: []}
      rules = Config.mutant_rules(config)
      whole = &%{covered: %{}, whole: %{rules => %{&1.hash => mark}}}
      index = %{index | seen: Map.new(index.files, fn {test, r} -> {test, whole.(r)} end)}

      git!(dir, ["checkout", "-q", "-b", "work"])
      File.write!(Path.join(dir, "test/a_test.exs"), "weakened")
      File.write!(Path.join(dir, "test/old_test.exs"), "weakened")
      File.write!(Path.join(dir, "test/support/helper.ex"), "changed")
      git!(dir, ["rm", "-q", "test/gone_test.exs"])
      git!(dir, ["-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "-am", "tests"])
      # Unknown to the index: its conventional source, lib/b.ex, whole.
      File.write!(Path.join(dir, "test/b_test.exs"), "weakened")

      scope = %{kind: :changed, ref: nil, files: []}
      assert {:ok, plan} = Plan.resolve(config, scope, index: index)

      assert plan.files == [
               %{path: "lib/a.ex", lines: MapSet.new([4, 5, 6])},
               %{path: "lib/b.ex", lines: :all},
               %{path: "lib/c.ex", lines: MapSet.new([2])},
               %{path: "lib/whole.ex", lines: :all}
             ]

      # A changed source file stays whole.
      File.write!(Path.join(dir, "lib/a.ex"), String.replace(@a, "x + 1", "x + 2"))
      assert {:ok, plan} = Plan.resolve(config, scope, index: index)
      assert %{path: "lib/a.ex", lines: :all} in plan.files

      # With no index, only the conventional sources.
      assert {:ok, plan} = Plan.resolve(config, scope, index: nil)
      assert paths(plan) == ["lib/a.ex", "lib/b.ex"]
    end

    test "--since: only the clauses whose lines changed, plus untracked files", %{tmp_dir: dir} do
      config = repo(dir, [{"lib/a.ex", @a}])
      File.write!(Path.join(dir, "lib/a.ex"), String.replace(@a, "x * 2", "x * 3"))
      File.write!(Path.join(dir, "lib/new.ex"), @a)

      assert {:ok, plan} = Plan.resolve(config, %{kind: :since, ref: "HEAD", files: []})
      assert [%{path: "lib/a.ex", lines: lines}, %{path: "lib/new.ex", lines: :all}] = plan.files
      assert lines == MapSet.new([5])

      assert {:ok, inventory} = Plan.inventory(plan, config, :gate)
      a = Enum.filter(inventory.mutants, &(&1.file == "lib/a.ex"))
      assert a != []
      assert Enum.all?(a, &(&1.function == {:g, 1}))
      assert Enum.any?(inventory.mutants, &(&1.file == "lib/new.ex" and &1.function == {:f, 1}))
    end

    test "--since with files: only the changed clauses of the named files", %{tmp_dir: dir} do
      config =
        repo(dir, [
          {"lib/a.ex", @a},
          {"lib/b.ex", @a},
          {"lib/skip.ex", @a},
          {".juggernaut.exs", ~S|[exclude: ["lib/skip.ex"]]|}
        ])

      for path <- ["lib/a.ex", "lib/b.ex", "lib/skip.ex"],
          do: File.write!(Path.join(dir, path), String.replace(@a, "x * 2", "x * 3"))

      File.write!(Path.join(dir, "lib/new.ex"), @a)
      File.write!(Path.join(dir, "lib/other.ex"), @a)

      # Named files are taken as --files takes them: globs, and exclude does not apply.
      scope = %{kind: :since, ref: "HEAD", files: ["lib/a.ex", "lib/skip.ex", "lib/n*.ex"]}
      assert {:ok, plan} = Plan.resolve(config, scope)

      assert plan.files == [
               %{path: "lib/a.ex", lines: MapSet.new([5])},
               %{path: "lib/new.ex", lines: :all},
               %{path: "lib/skip.ex", lines: MapSet.new([5])}
             ]

      assert {:error, %Error{type: :usage, message: message}} =
               Plan.resolve(config, %{scope | files: ["lib/none.ex"]})

      assert message =~ "lib/none.ex"

      # A named file with no change since the ref gives nothing.
      git!(dir, ["-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "-am", "b"])
      assert {:ok, %{files: []}} = Plan.resolve(config, %{scope | files: ["lib/b.ex"]})
    end

    test "--since and --changed read the same whatever the user's diff config says",
         %{tmp_dir: dir} do
      config = repo(dir, [{"lib/a.ex", @a}, {"lib/café.ex", @a}])

      for {key, value} <- [
            {"diff.mnemonicPrefix", "true"},
            {"diff.noprefix", "true"},
            {"diff.srcPrefix", "x/"},
            {"diff.dstPrefix", "y/"},
            {"core.quotePath", "true"}
          ],
          do: git!(dir, ["config", key, value])

      for path <- ["lib/a.ex", "lib/café.ex"],
          do: File.write!(Path.join(dir, path), String.replace(@a, "x * 2", "x * 3"))

      File.write!(Path.join(dir, "lib/new é.ex"), @a)

      assert {:ok, plan} = Plan.resolve(config, %{kind: :since, ref: "HEAD", files: []})

      assert plan.files == [
               %{path: "lib/a.ex", lines: MapSet.new([5])},
               %{path: "lib/café.ex", lines: MapSet.new([5])},
               %{path: "lib/new é.ex", lines: :all}
             ]

      assert {:ok, plan} = Plan.resolve(config, %{kind: :changed, ref: "HEAD", files: []})
      assert paths(plan) == ["lib/a.ex", "lib/café.ex", "lib/new é.ex"]
    end

    # HOL-185: only a diff that compared HEAD with itself is `base_is_head`.
    test "base_is_head: a diff at HEAD that found nothing in the working tree",
         %{tmp_dir: dir} do
      config = repo(dir, [{"lib/a.ex", @a}])
      changed = %{kind: :changed, ref: "main", files: []}
      since = %{kind: :since, ref: "HEAD", files: []}

      for scope <- [changed, since],
          do: assert({:ok, %{base_is_head: true}} = Plan.resolve(config, scope))

      for scope <- [
            %{kind: :full, ref: nil, files: []},
            %{kind: :files, ref: nil, files: ["lib/a.ex"]}
          ],
          do: assert({:ok, %{base_is_head: false}} = Plan.resolve(config, scope))

      File.write!(Path.join(dir, "lib/a.ex"), String.replace(@a, "x * 2", "x * 3"))

      for scope <- [changed, since],
          do: assert({:ok, %{base_is_head: false}} = Plan.resolve(config, scope))
    end

    # Review-0.6.0-e R2-N1: only an untracked file the scope looks at is something found
    # in the working tree; a stray one elsewhere does not hide a base at HEAD.
    test "base_is_head: an untracked file the scope does not look at is not found",
         %{tmp_dir: dir} do
      config = repo(dir, [{"lib/a.ex", @a}, {"test/test_helper.exs", "ExUnit.start()"}])
      changed = %{kind: :changed, ref: "main", files: []}
      since = %{kind: :since, ref: "HEAD", files: []}
      File.write!(Path.join(dir, "notes.txt"), "scratch")
      File.write!(Path.join(dir, "lib/notes.md"), "scratch")

      for scope <- [changed, since],
          do: assert({:ok, %{files: [], base_is_head: true}} = Plan.resolve(config, scope))

      # Under --since only the files it names count.
      File.write!(Path.join(dir, "lib/b.ex"), @a)
      named = %{since | files: ["lib/a.ex"]}
      assert {:ok, %{files: [], base_is_head: true}} = Plan.resolve(config, named)

      for scope <- [changed, since],
          do: assert({:ok, %{base_is_head: false}} = Plan.resolve(config, scope))

      # An untracked file that widens --changed (test support) is looked at too.
      File.rm!(Path.join(dir, "lib/b.ex"))
      File.mkdir_p!(Path.join(dir, "test/support"))
      File.write!(Path.join(dir, "test/support/fake.ex"), "fake")
      assert {:ok, %{base_is_head: false, warnings: [_widened]}} = Plan.resolve(config, changed)
      assert {:ok, %{base_is_head: true}} = Plan.resolve(config, since)
    end

    test "base_is_head: not when the diff found nothing but its base is not HEAD",
         %{tmp_dir: dir} do
      config = repo(dir, [{"lib/a.ex", @a}, {"notes.txt", "a"}])
      git!(dir, ["checkout", "-q", "-b", "work"])
      File.write!(Path.join(dir, "notes.txt"), "b")
      git!(dir, ["-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "-am", "notes"])

      # The since diff looks under paths only, so it finds nothing, against main, not HEAD.
      assert {:ok, %{files: [], base_is_head: false}} =
               Plan.resolve(config, %{kind: :since, ref: "main", files: []})
    end

    test "an unresolvable base is a usage error", %{tmp_dir: dir} do
      config = repo(dir, [{"lib/a.ex", @a}])

      assert {:error, %Error{type: :usage, message: message}} =
               Plan.resolve(config, %{kind: :changed, ref: "no-such-ref", files: []})

      assert message =~ "no-such-ref"
      assert message =~ "fatal:"
    end

    # HOL-178: git merge-base exits 1 and says nothing when the histories share no commit,
    # as in a shallow clone, which left a blank reason.
    test "a base with no commit in common with HEAD says so", %{tmp_dir: dir} do
      config = repo(dir, [{"lib/a.ex", @a}])
      git!(dir, ["checkout", "-q", "--orphan", "unrelated"])
      git!(dir, ["-c", "user.email=t@t", "-c", "user.name=t", "commit", "-qm", "other"])
      git!(dir, ["checkout", "-q", "main"])

      for kind <- [:changed, :since] do
        assert {:error, %Error{type: :usage, message: message}} =
                 Plan.resolve(config, %{kind: kind, ref: "unrelated", files: []})

        assert message ==
                 "cannot find the merge base of unrelated and HEAD: no common commit: is this " <>
                   "a shallow clone? Fetch the history with git fetch --unshallow, or " <>
                   "fetch-depth: 0 in actions/checkout (name files with --files to run " <>
                   "without git)"
      end
    end

    test "a git warning on stderr never reaches the changed-file listings", %{tmp_dir: dir} do
      config = repo(dir, [{"lib/a.ex", @a}])
      git!(dir, ["config", "core.autocrlf", "true"])
      File.write!(Path.join(dir, "lib/a.ex"), String.replace(@a, "x * 2", "x * 3"))
      File.write!(Path.join(dir, "lib/new.ex"), @a)
      assert git!(dir, ["diff", "--name-only", "HEAD"]) =~ "LF will be replaced by CRLF"

      assert {:ok, plan} = Plan.resolve(config, %{kind: :changed, ref: "HEAD", files: []})
      assert paths(plan) == ["lib/a.ex", "lib/new.ex"]
    end
  end

  describe "resolve/3 with --core" do
    @mixed """
    defmodule Shop.Edge do
      def edge(x), do: x - 1
    end

    defmodule Shop.Cart do
      def total(x), do: x + 1
    end
    """

    test "adds every file a core glob names, and the core modules' clauses of a mixed file",
         %{tmp_dir: dir} do
      config =
        project(
          dir,
          [
            {"lib/core/a.ex", @a},
            {"lib/core/skip.ex", @a},
            {"lib/mixed.ex", @mixed},
            {"lib/other.ex", @a}
          ],
          ~S|[core: ["lib/core/**", Shop.Cart], exclude: ["lib/core/skip.ex"]]|
        )

      assert {:ok, plan} =
               Plan.resolve(config, %{kind: :files, ref: nil, files: ["lib/other.ex"], core: true})

      assert [
               %{path: "lib/core/a.ex", lines: :all},
               %{path: "lib/mixed.ex", lines: lines},
               %{path: "lib/other.ex", lines: :all}
             ] = plan.files

      assert lines == MapSet.new([6])
      assert plan.scope.core

      {:ok, inventory} = Plan.inventory(plan, config, :gate)
      mixed = Enum.filter(inventory.mutants, &(&1.file == "lib/mixed.ex"))
      assert mixed != [] and Enum.all?(mixed, &(&1.module == Shop.Cart))
    end

    test "a file whose every module is core is whole; a module pattern with .* takes submodules",
         %{tmp_dir: dir} do
      config =
        project(
          dir,
          [{"lib/mixed.ex", @mixed}, {"lib/a.ex", @a}],
          ~S|[core: ["Shop.*"]]|
        )

      assert {:ok, plan} = Plan.resolve(config, %{kind: :full, ref: nil, files: [], core: true})

      assert plan.files == [
               %{path: "lib/a.ex", lines: :all},
               %{path: "lib/mixed.ex", lines: :all}
             ]

      assert {:ok, plan} =
               Plan.resolve(config, %{kind: :files, ref: nil, files: ["lib/a.ex"], core: true})

      assert plan.files == [
               %{path: "lib/a.ex", lines: :all},
               %{path: "lib/mixed.ex", lines: :all}
             ]
    end

    test "joins the changed clauses of --since: a core file is whole", %{tmp_dir: dir} do
      config =
        repo(dir, [
          {"lib/a.ex", @a},
          {"lib/b.ex", @a},
          {".juggernaut.exs", ~S|[core: ["lib/b.ex"]]|}
        ])

      for path <- ["lib/a.ex", "lib/b.ex"],
          do: File.write!(Path.join(dir, path), String.replace(@a, "x * 2", "x * 3"))

      assert {:ok, plan} =
               Plan.resolve(config, %{kind: :since, ref: "HEAD", files: [], core: true})

      assert plan.files == [
               %{path: "lib/a.ex", lines: MapSet.new([5])},
               %{path: "lib/b.ex", lines: :all}
             ]
    end

    test "is a usage error when core is empty or a pattern names no source file",
         %{tmp_dir: dir} do
      config = project(dir, [{"lib/a.ex", @a}])
      scope = %{kind: :full, ref: nil, files: [], core: true}

      assert {:error, %Error{type: :usage, message: message}} = Plan.resolve(config, scope)
      assert message =~ "--core"
      assert message =~ "core"

      File.write!(
        Path.join(dir, ".juggernaut.exs"),
        ~S|[core: ["lib/gone/**", Shop.Gone, "A"], exclude: ["lib/a.ex"]]|
      )

      {:ok, config} = Config.load(dir, %{})
      assert {:error, %Error{type: :usage, message: message}} = Plan.resolve(config, scope)
      assert message =~ ~S|"lib/gone/**"|
      assert message =~ "Shop.Gone"
      # lib/a.ex defines A, but it is excluded.
      assert message =~ ~S|"A"|
    end

    test "without core: true the core is not added", %{tmp_dir: dir} do
      config = project(dir, [{"lib/a.ex", @a}, {"lib/b.ex", @a}], ~S|[core: ["lib/b.ex"]]|)

      assert {:ok, plan} = Plan.resolve(config, %{kind: :files, ref: nil, files: ["lib/a.ex"]})
      assert paths(plan) == ["lib/a.ex"]
    end
  end

  # HOL-186: a core pattern that names no source file under paths (less exclude) is a
  # config error in every scope, checked against the project's files rather than the
  # scope's, so a scope that plans nothing still passes. `unmatched_core: :warn` keeps the
  # 0.5 warning (HOL-176); `--core` refuses such a pattern either way, as before.
  describe "resolve/3 and a core pattern that names nothing" do
    @scopes [
      %{kind: :full, ref: nil, files: []},
      %{kind: :files, ref: nil, files: ["lib/a.ex"]},
      %{kind: :changed, ref: "main", files: []},
      %{kind: :since, ref: "main", files: []}
    ]

    test "is a config error in every scope, naming the patterns", %{tmp_dir: dir} do
      config =
        repo(dir, [
          {"lib/a.ex", @a},
          {".juggernaut.exs", ~S|[core: ["lib/biling/**", A, Demo.Nope]]|}
        ])

      for scope <- @scopes do
        assert {:error, %Error{type: :config} = error} = Plan.resolve(config, scope)

        assert error.message ==
                 ~S|.juggernaut.exs: the core patterns "lib/biling/**", Demo.Nope name no | <>
                   "source file under paths (less exclude): fix or remove them, or set " <>
                   "unmatched_core: :warn to hold the code they mean to the changed " <>
                   "threshold with a warning"

        assert error.details == %{
                 file: ".juggernaut.exs",
                 patterns: ["lib/biling/**", "Demo.Nope"]
               }
      end
    end

    test "names one pattern in the singular", %{tmp_dir: dir} do
      config = project(dir, [{"lib/a.ex", @a}], ~S|[core: ["Gone.*"]]|)

      assert {:error, %Error{type: :config, message: message}} =
               Plan.resolve(config, %{kind: :full, ref: nil, files: []})

      assert message ==
               ~S|.juggernaut.exs: the core pattern "Gone.*" names no source file under | <>
                 "paths (less exclude): fix or remove it, or set unmatched_core: :warn to " <>
                 "hold the code it means to the changed threshold with a warning"
    end

    test "is checked against the project, so a scope that plans nothing passes",
         %{tmp_dir: dir} do
      config =
        repo(dir, [
          {"lib/a.ex", @a},
          {"lib/b.ex", @a},
          {".juggernaut.exs", ~S|[core: ["lib/b.ex", A]]|}
        ])

      # Nothing changed since main: the empty diff plans nothing, and that is no error.
      for scope <- Enum.drop(@scopes, 2) do
        assert {:ok, %{files: []}} = Plan.resolve(config, scope)
      end

      # A pattern that names a file outside the scope is matched all the same.
      assert {:ok, plan} = Plan.resolve(config, %{kind: :files, ref: nil, files: ["lib/a.ex"]})
      assert paths(plan) == ["lib/a.ex"]
    end

    test "an excluded file matches no core pattern", %{tmp_dir: dir} do
      config =
        project(dir, [{"lib/a.ex", @a}], ~S|[core: ["lib/a.ex"], exclude: ["lib/a.ex"]]|)

      assert {:error, %Error{type: :config, details: %{patterns: ["lib/a.ex"]}}} =
               Plan.resolve(config, %{kind: :full, ref: nil, files: []})
    end

    test "an empty core names nothing to check", %{tmp_dir: dir} do
      config = project(dir, [{"lib/a.ex", @a}])
      assert {:ok, _plan} = Plan.resolve(config, %{kind: :full, ref: nil, files: []})
    end

    test "unmatched_core: :warn lets the run go on, and the inventory warn", %{tmp_dir: dir} do
      config =
        repo(dir, [
          {"lib/a.ex", @a},
          {".juggernaut.exs", ~S|[core: ["lib/biling/**"], unmatched_core: :warn]|}
        ])

      for scope <- @scopes, do: assert({:ok, _plan} = Plan.resolve(config, scope))

      {:ok, plan} = Plan.resolve(config, %{kind: :full, ref: nil, files: []})
      {:ok, inventory} = Plan.inventory(plan, config, :gate)
      assert [%{code: :unmatched_core, patterns: ["lib/biling/**"]}] = inventory.warnings
    end

    test "--core refuses it with or without the opt-out, as a usage error", %{tmp_dir: dir} do
      scope = %{kind: :full, ref: nil, files: [], core: true}

      for opt_out <- ["", ", unmatched_core: :warn"] do
        config = project(dir, [{"lib/a.ex", @a}], ~s|[core: ["Gone.*"]#{opt_out}]|)

        assert {:error, %Error{type: :usage, message: message}} = Plan.resolve(config, scope)
        assert message =~ "--core: no source file"
      end
    end
  end

  describe "inventory/3" do
    test "gives short ids, compile-time counts and warns of a route that matched nothing in a full scan",
         %{tmp_dir: dir} do
      config = project(dir, [{"lib/a.ex", @a}], "[raw_calls: [{Nope, :never}]]")
      {:ok, plan} = Plan.resolve(config, %{kind: :full, ref: nil, files: []})
      assert {:ok, inventory} = Plan.inventory(plan, config, :gate)

      assert Enum.all?(inventory.mutants, &(&1.id =~ ~r/\AA\.[fg]\/1:\w+:[0-9a-f]{7,}\z/))
      assert inventory.files == [%{path: "lib/a.ex", compile_time: 0, directives: []}]
      assert [%{code: :unused_route, message: message}] = inventory.warnings
      assert message =~ "Nope"
    end

    # HOL-176: under `unmatched_core: :warn` (HOL-186) a core pattern that names nothing
    # holds that code to `changed`, not `core`, and every run warns of it, whatever its scope.
    test "warns of the core patterns that name no source file, in any scope", %{tmp_dir: dir} do
      nested = "defmodule Shop do\n  defmodule Cart do\n    def f(x), do: x\n  end\nend\n"

      config =
        project(
          dir,
          [{"lib/a.ex", @a}, {"lib/shop.ex", nested}],
          ~S|[core: ["lib/biling/**", "lib/a.ex", Demo.Nope, Shop.Cart, "Shop.*", "Gone.*"], unmatched_core: :warn]|
        )

      {:ok, plan} = Plan.resolve(config, %{kind: :files, ref: nil, files: ["lib/a.ex"]})
      assert {:ok, inventory} = Plan.inventory(plan, config, :gate)

      assert [%{code: :unmatched_core, file: ".juggernaut.exs", line: nil, message: message} = w] =
               inventory.warnings

      assert message ==
               ~S|the core patterns "lib/biling/**", Demo.Nope, "Gone.*" name no source file | <>
                 "under paths (less exclude), so the code they mean is held to the changed " <>
                 "threshold, not the core one"

      assert w.patterns == ["lib/biling/**", "Demo.Nope", "Gone.*"]

      assert [%{message: one, patterns: ["Gone.*"]}] =
               core_warnings(
                 project(
                   dir,
                   [{"lib/a.ex", @a}],
                   ~S|[core: [A, "Gone.*"], unmatched_core: :warn]|
                 )
               )

      assert one ==
               ~S|the core pattern "Gone.*" names no source file under paths (less exclude), | <>
                 "so the code it means is held to the changed threshold, not the core one"

      assert core_warnings(project(dir, [{"lib/a.ex", @a}], "[core: [A]]")) == []
      assert core_warnings(project(dir, [{"lib/a.ex", @a}], "[]")) == []
    end

    # HOL-186: an exclude glob that excludes nothing is only a warning, as in Stryker: it
    # cannot hold code to the wrong threshold, it only fails to leave code out.
    test "warns of each exclude glob that excludes no source file, in any scope",
         %{tmp_dir: dir} do
      config =
        project(
          dir,
          [{"lib/a.ex", @a}, {"lib/skip.ex", @a}, {"lib/notes.txt", ""}],
          ~S|[exclude: ["lib/skip.ex", "lib/gone/**", "lib/notes.txt"]]|
        )

      {:ok, plan} = Plan.resolve(config, %{kind: :files, ref: nil, files: ["lib/a.ex"]})
      assert {:ok, inventory} = Plan.inventory(plan, config, :gate)

      assert inventory.warnings == [
               %{
                 code: :unused_exclude,
                 message: ~S|the exclude glob "lib/gone/**" excludes no source file under paths|,
                 file: ".juggernaut.exs",
                 line: nil
               },
               %{
                 code: :unused_exclude,
                 message:
                   ~S|the exclude glob "lib/notes.txt" excludes no source file under paths|,
                 file: ".juggernaut.exs",
                 line: nil
               }
             ]

      config =
        project(dir, [{"lib/a.ex", @a}, {"lib/skip.ex", @a}], ~S|[exclude: ["lib/skip.ex"]]|)

      {:ok, plan} = Plan.resolve(config, %{kind: :full, ref: nil, files: []})
      assert {:ok, %{warnings: []}} = Plan.inventory(plan, config, :gate)
    end

    # HOL-217: `mutare:ignore` is honoured only because the default ignore_prefixes lists
    # it, and 1.0 drops it from the default: a run that honours one says so, once.
    test "warns once of the mutare:ignore comments the default prefixes honoured",
         %{tmp_dir: dir} do
      a = """
      defmodule A do
        # mutare:ignore
        def f(x), do: x + 1

        def g(x) do
          # mutare:ignore
          x * 2
        end

        # juggernaut:ignore kept
        def h(x), do: x - 1
      end
      """

      b = "defmodule B do\n  # mutare:ignore\n  def f(x), do: x + 1\nend\n"
      config = project(dir, [{"lib/a.ex", a}, {"lib/b.ex", b}])
      assert config.deprecated_prefixes == ["mutare:ignore"]

      {:ok, plan} = Plan.resolve(config, %{kind: :full, ref: nil, files: []})
      assert {:ok, inventory} = Plan.inventory(plan, config, :gate)

      assert inventory.warnings == [
               %{
                 code: :deprecated_ignore_prefix,
                 message:
                   "3 mutare:ignore comments were honoured (lib/a.ex:2, lib/a.ex:6, " <>
                     "lib/b.ex:2) only because the default ignore_prefixes lists " <>
                     "mutare:ignore, which 1.0 drops: write juggernaut:ignore with a reason " <>
                     ~S|instead, or list "mutare:ignore" in ignore_prefixes to keep them|,
                 file: nil,
                 line: nil
               }
             ]

      {:ok, plan} = Plan.resolve(config, %{kind: :files, ref: nil, files: ["lib/b.ex"]})
      assert {:ok, %{warnings: [%{message: one}]}} = Plan.inventory(plan, config, :gate)

      assert one ==
               "1 mutare:ignore comment was honoured (lib/b.ex:2) only because the default " <>
                 "ignore_prefixes lists mutare:ignore, which 1.0 drops: write " <>
                 ~S|juggernaut:ignore with a reason instead, or list "mutare:ignore" in | <>
                 "ignore_prefixes to keep it"
    end

    test "names the first five mutare:ignore comments it honoured, and counts the rest",
         %{tmp_dir: dir} do
      clauses = for i <- 1..7, do: "  # mutare:ignore\n  def f#{i}(x), do: x + #{i}\n"
      config = project(dir, [{"lib/a.ex", "defmodule A do\n#{Enum.join(clauses)}end\n"}])

      {:ok, plan} = Plan.resolve(config, %{kind: :full, ref: nil, files: []})
      assert {:ok, %{warnings: [%{message: message}]}} = Plan.inventory(plan, config, :gate)

      assert message =~
               "7 mutare:ignore comments were honoured (lib/a.ex:2, lib/a.ex:4, lib/a.ex:6, " <>
                 "lib/a.ex:8, lib/a.ex:10 and 2 more) only because"
    end

    test "names the honoured mutare:ignore comments in line order, not mutant order",
         %{tmp_dir: dir} do
      # The file directive at the end covers f, before the line directive that covers g.
      source = """
      defmodule A do
        def f(x), do: x + 1

        # mutare:ignore
        def g(x), do: x - 1
      end
      # mutare:ignore-file
      """

      config = project(dir, [{"lib/a.ex", source}])
      {:ok, plan} = Plan.resolve(config, %{kind: :full, ref: nil, files: []})
      assert {:ok, %{warnings: [%{message: message}]}} = Plan.inventory(plan, config, :gate)
      assert message =~ "(lib/a.ex:4, lib/a.ex:7) only because"
    end

    test "does not warn of mutare:ignore when ignore_prefixes lists it", %{tmp_dir: dir} do
      b = "defmodule B do\n  # mutare:ignore\n  def f(x), do: x + 1\nend\n"

      config =
        project(
          dir,
          [{"lib/b.ex", b}],
          ~S|[ignore_prefixes: ["juggernaut:ignore", "mutare:ignore"]]|
        )

      assert config.deprecated_prefixes == []
      {:ok, plan} = Plan.resolve(config, %{kind: :full, ref: nil, files: []})
      assert {:ok, %{warnings: [], mutants: mutants}} = Plan.inventory(plan, config, :gate)
      assert Enum.all?(mutants, & &1.ignore)
    end

    test "warns of an unused route only in a full scan", %{tmp_dir: dir} do
      config = project(dir, [{"lib/a.ex", @a}], "[raw_calls: [{Nope, :never}]]")
      {:ok, plan} = Plan.resolve(config, %{kind: :files, ref: nil, files: ["lib/a.ex"]})
      assert {:ok, %{warnings: []}} = Plan.inventory(plan, config, :gate)
    end

    test "orders the warnings: the files' own, unused routes, core patterns, exclude globs, prefixes",
         %{tmp_dir: dir} do
      source =
        "defmodule A do\n  # juggernaut:ingore\n  def f(x), do: x + 1\n  # mutare:ignore\n" <>
          "  def g(x), do: x - 1\nend\n"

      config =
        project(
          dir,
          [{"lib/a.ex", source}],
          ~S|[raw_calls: [{Nope, :never}], skip_calls: [{Gone, :never}], core: ["Gone.*"],
            unmatched_core: :warn, exclude: ["lib/gone.ex"]]|
        )

      {:ok, plan} = Plan.resolve(config, %{kind: :full, ref: nil, files: []})
      assert {:ok, inventory} = Plan.inventory(plan, config, :gate)

      assert [
               %{code: :unknown_verb},
               %{message: nope},
               %{message: gone},
               %{code: :unmatched_core},
               %{code: :unused_exclude},
               %{code: :deprecated_ignore_prefix}
             ] =
               inventory.warnings

      assert nope == "route {Nope, :never} matched no call"
      assert gone == "route {Gone, :never} matched no call"
    end

    # A module pattern is looked for only in files that hold its last name: these find
    # their module in a file that does not hold the whole pattern's text.
    test "finds a nested or wildcard module pattern by its last name", %{tmp_dir: dir} do
      nested = "defmodule Shop do\n  defmodule Cart do\n    def f(x), do: x\n  end\nend\n"
      files = [{"lib/a.ex", @a}, {"lib/shop.ex", nested}]

      assert core_warnings(project(dir, files, "[core: [Shop.Cart]]")) == []
      assert core_warnings(project(dir, files, ~S|[core: ["Shop.*"]]|)) == []
    end

    defp core_warnings(config) do
      {:ok, plan} = Plan.resolve(config, %{kind: :full, ref: nil, files: []})
      {:ok, inventory} = Plan.inventory(plan, config, :gate)
      Enum.filter(inventory.warnings, &(&1.code == :unmatched_core))
    end

    test "the inner lane keeps arid calls in core code, whether core names files or modules",
         %{tmp_dir: dir} do
      source = """
      defmodule Demo.Core do
        require Logger
        def f(x) do
          Logger.info("x")
          IO.puts("y")
          x + 1
        end
      end

      defmodule Demo.Edge do
        def g(x) do
          IO.puts("z")
          x + 1
        end
      end
      """

      counts =
        for core <- [~S|["Demo.Core"]|, ~S|[Demo.Core]|, ~S|["lib/core.ex"]|], into: %{} do
          File.rm_rf!(dir)
          File.mkdir_p!(dir)
          config = project(dir, [{"lib/core.ex", source}], "[core: #{core}]")
          {:ok, plan} = Plan.resolve(config, %{kind: :full, ref: nil, files: []})
          {:ok, gate} = Plan.inventory(plan, config, :gate)
          {:ok, inner} = Plan.inventory(plan, config, :inner)
          count = &Enum.count(&1.mutants, fn m -> m.module == Demo.Core end)
          {core, {count.(gate), count.(inner), inner, gate}}
        end

      {gate, inner, inventory, by_gate} = counts[~S|["Demo.Core"]|]
      assert gate == inner
      assert Enum.any?(inventory.mutants, &(&1.module == Demo.Core and &1.original == ~S|"x"|))
      # Outside core, the IO line is gone and one mutant per line is kept.
      refute Enum.any?(inventory.mutants, &(&1.module == Demo.Edge and &1.original == ~S|"z"|))
      # The gate leaves no call out as arid.
      assert Enum.any?(by_gate.mutants, &(&1.module == Demo.Edge and &1.original == ~S|"z"|))
      assert {^gate, ^gate, _inner, _gate} = counts[~S|[Demo.Core]|]
      # A file glob makes the whole file core, Demo.Edge too.
      {_count, _inner_count, by_file, _gate} = counts[~S|["lib/core.ex"]|]
      assert Enum.any?(by_file.mutants, &(&1.original == ~S|"z"|))
    end

    test "skip_calls holds in every lane, arid_calls in the inner lane alone", %{tmp_dir: dir} do
      source = """
      defmodule A do
        def f(x) do
          Audit.note("skipped")
          Metrics.count("arid")
          String.trim("kept" <> x)
        end
      end
      """

      config =
        project(
          dir,
          [{"lib/a.ex", source}],
          "[skip_calls: [{Audit, :note}], arid_calls: [{Metrics, :count}]]"
        )

      {:ok, plan} = Plan.resolve(config, %{kind: :full, ref: nil, files: []})

      for {lane, arid?} <- [gate: true, inner: false] do
        {:ok, %{mutants: [_ | _] = mutants}} = Plan.inventory(plan, config, lane)
        texts = Enum.map(mutants, & &1.original)
        assert {lane, ~S|"arid"| in texts} == {lane, arid?}
        refute ~S|"skipped"| in texts
      end
    end

    test "a planned file that is gone stops the inventory with a usage error", %{tmp_dir: dir} do
      config = project(dir, [{"lib/a.ex", @a}])
      {:ok, plan} = Plan.resolve(config, %{kind: :full, ref: nil, files: []})
      File.rm!(Path.join(dir, "lib/a.ex"))

      assert {:error, %Error{type: :usage, details: %{file: "lib/a.ex"}} = error} =
               Plan.inventory(plan, config, :gate)

      assert error.message == "cannot read lib/a.ex: no such file or directory"
    end

    test "a file that does not parse stops the inventory with a usage error", %{tmp_dir: dir} do
      config = project(dir, [{"lib/a.ex", "defmodule A do\n  def f(, do: 1\nend\n"}])
      {:ok, plan} = Plan.resolve(config, %{kind: :full, ref: nil, files: []})

      assert {:error, %Error{type: :usage, message: "lib/a.ex:2:" <> _rest}} =
               Plan.inventory(plan, config, :gate)
    end
  end

  # HOL-185: a core file made only of code Juggernaut does not mutate, or whose mutants were
  # all ignored, equivalent or not compiled, scores nothing, so its core 100% says nothing.
  describe "unscored_core/3" do
    test "the core files planned whole that scored no core mutant, sorted", %{tmp_dir: dir} do
      config =
        project(
          dir,
          [
            {"lib/a.ex", @a},
            {"lib/shape.ex", "defmodule Shape do\n  defstruct [:x]\nend\n"},
            # One core module beside one that is not: the file is core.
            {"lib/mixed.ex",
             "defmodule Core.M do\n  defstruct [:x]\nend\n\ndefmodule Edge do\nend\n"},
            {"lib/plain.ex", "defmodule Plain do\n  defstruct [:x]\nend\n"}
          ],
          ~S|[core: ["lib/a.ex", "lib/shape.ex", "Core.*"]]|
        )

      files = [
        %{path: "lib/shape.ex", lines: :all},
        %{path: "lib/plain.ex", lines: :all},
        %{path: "lib/mixed.ex", lines: :all},
        %{path: "lib/a.ex", lines: :all}
      ]

      assert Plan.unscored_core(config, files, MapSet.new(["lib/a.ex"])) ==
               ["lib/mixed.ex", "lib/shape.ex"]

      assert Plan.unscored_core(
               config,
               files,
               MapSet.new(["lib/a.ex", "lib/shape.ex", "lib/mixed.ex"])
             ) ==
               []
    end

    test "a file planned in part is not listed: its other lines may hold its mutants",
         %{tmp_dir: dir} do
      config = project(dir, [{"lib/a.ex", @a}], ~S|[core: ["lib/a.ex"]]|)
      files = [%{path: "lib/a.ex", lines: MapSet.new([1])}]
      assert Plan.unscored_core(config, files, MapSet.new()) == []
    end
  end

  describe "core?/3" do
    test "file globs and module patterns" do
      patterns = ["lib/core/**", Shop.Cart, "Shop.Billing.*", "Shop.Exact"]
      assert Plan.core?(patterns, "lib/core/a.ex", Any)
      assert Plan.core?(patterns, "lib/x.ex", Shop.Cart)
      assert Plan.core?(patterns, "lib/x.ex", Shop.Billing.Invoice)
      refute Plan.core?(patterns, "lib/x.ex", Shop.Billing)
      assert Plan.core?(patterns, "lib/x.ex", Shop.Exact)
      refute Plan.core?(patterns, "lib/x.ex", Shop.Exactly)
      refute Plan.core?(patterns, "lib/x.ex", nil)
    end
  end

  describe "core_files/1" do
    @multi """
    defmodule Shop.Cart do
      def total(x) do
        x +
          1
      end
    end

    defmodule Shop.Edge do
      def edge(x), do: x - 1
    end
    """

    test "an empty core is a usage error naming --core", %{tmp_dir: dir} do
      config = project(dir, [{"lib/a.ex", @a}])
      assert {:error, %Error{} = error} = Plan.core_files(config)

      assert error.message ==
               "--core adds the core, but `core` in .juggernaut.exs names no file or module"

      assert error.details == %{option: "--core"}
    end

    test "each glob adds what it matches; a file both select is whole, once", %{tmp_dir: dir} do
      config =
        project(
          dir,
          [{"lib/a.ex", @a}, {"lib/b.ex", @a}, {"lib/shop.ex", @multi}, {"lib/none.ex", @a}],
          ~S|[core: ["lib/a.ex", "lib/b.ex", "lib/shop.ex", Shop.Cart]]|
        )

      assert {:ok, files} = Plan.core_files(config)

      assert Enum.sort_by(files, & &1.path) == [
               %{path: "lib/a.ex", lines: :all},
               %{path: "lib/b.ex", lines: :all},
               %{path: "lib/shop.ex", lines: :all}
             ]
    end

    test "a module pattern takes the lines of every clause of its module, and no other file",
         %{tmp_dir: dir} do
      config =
        project(
          dir,
          [
            {"lib/shop.ex", @multi},
            {"lib/a.ex", @a},
            {"lib/bad.ex", "defmodule Bad do\n  def f(, do: 1\n"}
          ],
          ~S|[core: [Shop.Cart]]|
        )

      assert {:ok, [%{path: "lib/shop.ex", lines: lines}]} = Plan.core_files(config)
      assert lines == MapSet.new(2..5)
    end

    test "a module any one of several module patterns names is core", %{tmp_dir: dir} do
      config =
        project(dir, [{"lib/shop.ex", @multi}, {"lib/a.ex", @a}], ~S|[core: [Shop.Cart, A]]|)

      assert {:ok, files} = Plan.core_files(config)

      assert Enum.sort_by(files, & &1.path) == [
               %{path: "lib/a.ex", lines: :all},
               %{path: "lib/shop.ex", lines: MapSet.new(2..5)}
             ]
    end

    test "unmatched patterns are named, globs first, in one usage error", %{tmp_dir: dir} do
      config = project(dir, [{"lib/a.ex", @a}], ~S|[core: [Shop.Gone, "lib/gone/**"]]|)
      assert {:error, %Error{} = error} = Plan.core_files(config)

      assert error.message ==
               ~S|--core: no source file under paths (less exclude) matches the core patterns "lib/gone/**", Shop.Gone|

      assert error.details == %{option: "--core", patterns: [~S|"lib/gone/**"|, "Shop.Gone"]}

      config = project(dir, [{"lib/a.ex", @a}], ~S|[core: [Shop.Gone]]|)
      assert {:error, %Error{} = error} = Plan.core_files(config)

      assert error.message ==
               "--core: no source file under paths (less exclude) matches the core pattern Shop.Gone"
    end

    test "--since and a module pattern in one file join their lines", %{tmp_dir: dir} do
      config =
        repo(dir, [
          {"lib/shop.ex", @multi},
          {".juggernaut.exs", ~S|[core: [Shop.Cart]]|}
        ])

      File.write!(Path.join(dir, "lib/shop.ex"), String.replace(@multi, "x - 1", "x - 2"))

      assert {:ok, plan} =
               Plan.resolve(config, %{kind: :since, ref: "HEAD", files: [], core: true})

      assert plan.files == [%{path: "lib/shop.ex", lines: MapSet.new([2, 3, 4, 5, 9])}]
    end
  end

  describe "--changed and the tests it covers" do
    test "a changed test file under a configured test path gives its conventional source",
         %{tmp_dir: dir} do
      config =
        repo(dir, [
          {"lib/a.ex", @a},
          {"spec/a_test.exs", "test"},
          {".juggernaut.exs", ~S|[test_paths: ["spec"]]|}
        ])

      git!(dir, ["checkout", "-q", "-b", "work"])
      File.write!(Path.join(dir, "spec/a_test.exs"), "weakened")
      git!(dir, ["-c", "user.email=t@t", "-c", "user.name=t", "commit", "-qam", "weaken"])

      assert {:ok, plan} = Plan.resolve(config, %{kind: :changed, ref: "main", files: []})
      assert plan.files == [%{path: "lib/a.ex", lines: :all}]
    end

    test "reads the coverage index on disk for the functions a changed test ran",
         %{tmp_dir: dir} do
      config = repo(dir, [{"lib/a.ex", @a}, {"test/a_test.exs", "test"}])
      git!(dir, ["checkout", "-q", "-b", "work"])
      File.write!(Path.join(dir, "test/a_test.exs"), "weakened")
      git!(dir, ["-c", "user.email=t@t", "-c", "user.name=t", "commit", "-qam", "weaken"])

      index = %Index{
        globals: "g",
        key_sets: %{},
        files: %{
          "test/a_test.exs" => %{
            hash: Index.content_hash("test"),
            hit_functions: %{"lib/a.ex" => [Footprint.key(A, :g, 1)]}
          }
        }
      }

      # A whole run probed each, with every test.
      mark = %{tests: :every_test, sources: []}
      rules = Config.mutant_rules(config)
      whole = &%{covered: %{}, whole: %{rules => %{&1.hash => mark}}}
      index = %{index | seen: Map.new(index.files, fn {test, r} -> {test, whole.(r)} end)}

      path = dir |> Store.root() |> Layout.coverage_index_file()
      :ok = Index.write(path, index)

      assert {:ok, plan} = Plan.resolve(config, %{kind: :changed, ref: "main", files: []})
      assert plan.files == [%{path: "lib/a.ex", lines: MapSet.new(4..6)}]
    end

    # HOL-299: a changed test the index does not know is followed by name, a guess, so the
    # run says so; `require_index` refuses it.
    defp weaken!(dir, tests) do
      git!(dir, ["checkout", "-q", "-b", "work"])
      for test <- tests, do: File.write!(Path.join(dir, test), "weakened")
      git!(dir, ["-c", "user.email=t@t", "-c", "user.name=t", "commit", "-qam", "weaken"])
    end

    # The rules that choose the mutants of the project at `dir` now.
    defp rules(dir) do
      {:ok, config} = Config.load(dir, %{})
      Config.mutant_rules(config)
    end

    # The index a whole run over the tests `dir` has on main left.
    defp known(dir, tests) do
      seen =
        Map.new(tests, fn test ->
          hash = Index.content_hash(git!(dir, ["show", "main:" <> test]))
          marks = %{hash => %{tests: :every_test, sources: ["lib/a.ex"]}}
          {test, %{covered: %{"lib/a.ex" => ["Elixir.A|f/1"]}, whole: %{rules(dir) => marks}}}
        end)

      %Index{globals: "g", seen: seen}
    end

    test "records each changed test the index does not know and what it was followed by",
         %{tmp_dir: dir} do
      config =
        repo(dir, [
          {"lib/a.ex", @a},
          {"lib/b.ex", @a},
          {"test/a_test.exs", "a"},
          {"test/b_test.exs", "b"},
          {"test/x_test.exs", "x"}
        ])

      weaken!(dir, ["test/a_test.exs", "test/b_test.exs", "test/x_test.exs"])
      scope = %{kind: :changed, ref: nil, files: []}

      assert {:ok, plan} = Plan.resolve(config, scope, index: known(dir, ["test/a_test.exs"]))

      assert plan.scope.followed_by_name == [
               %{test: "test/b_test.exs", sources: ["lib/b.ex"]},
               %{test: "test/x_test.exs", sources: []}
             ]

      assert {:ok, inventory} = Plan.inventory(plan, config, :gate)

      assert [
               %{code: :test_followed_by_name, file: "test/b_test.exs", line: nil} = b,
               %{code: :test_followed_by_name, file: "test/x_test.exs", line: nil} = x
             ] = Enum.filter(inventory.warnings, &(&1.code == :test_followed_by_name))

      assert b.sources == ["lib/b.ex"]
      assert x.sources == []

      assert b.message ==
               "the coverage index does not know the changed test test/b_test.exs, so it " <>
                 "is followed by name: lib/b.ex, whole"

      assert x.message ==
               "the coverage index does not know the changed test test/x_test.exs, and no " <>
                 "source file has its name, so code it covered at the base may not be followed"
    end

    test "names every source a test is followed by, between the core and exclude warnings",
         %{tmp_dir: dir} do
      config =
        repo(dir, [
          {"lib/a.ex", @a},
          {"src/a.ex", @a},
          {"test/a_test.exs", "a"},
          {".juggernaut.exs", ~S|[paths: ["lib", "src"], core: ["Gone.*"], unmatched_core: :warn,
               exclude: ["lib/gone.ex"]]|}
        ])

      weaken!(dir, ["test/a_test.exs"])

      assert {:ok, plan} =
               Plan.resolve(config, %{kind: :changed, ref: nil, files: []}, index: nil)

      assert {:ok, inventory} = Plan.inventory(plan, config, :gate)

      assert [
               %{code: :unmatched_core},
               %{code: :test_followed_by_name} = followed,
               %{code: :unused_exclude}
             ] = inventory.warnings

      assert followed.message ==
               "the coverage index does not know the changed test test/a_test.exs, so it " <>
                 "is followed by name: lib/a.ex, src/a.ex, whole"
    end

    test "records nothing when the index knows every changed test", %{tmp_dir: dir} do
      config = repo(dir, [{"lib/a.ex", @a}, {"test/a_test.exs", "a"}])
      weaken!(dir, ["test/a_test.exs"])
      scope = %{kind: :changed, ref: nil, files: []}

      assert {:ok, plan} = Plan.resolve(config, scope, index: known(dir, ["test/a_test.exs"]))
      refute Map.has_key?(plan.scope, :followed_by_name)
      assert {:ok, inventory} = Plan.inventory(plan, config, :gate)
      assert inventory.warnings == []
    end

    test "require_index refuses a changed test the index does not know, naming each",
         %{tmp_dir: dir} do
      config =
        repo(dir, [
          {"lib/a.ex", @a},
          {"lib/b.ex", @a},
          {"test/a_test.exs", "a"},
          {"test/b_test.exs", "b"},
          {"test/x_test.exs", "x"},
          {".juggernaut.exs", "[require_index: true]"}
        ])

      assert config.require_index
      weaken!(dir, ["test/a_test.exs", "test/b_test.exs", "test/x_test.exs"])
      scope = %{kind: :changed, ref: nil, files: []}

      assert {:error, %Error{type: :usage} = error} =
               Plan.resolve(config, scope, index: known(dir, ["test/a_test.exs"]))

      assert error.message ==
               "require_index: the coverage index does not know the changed test files " <>
                 "test/b_test.exs, test/x_test.exs, which existed at the base, so they would " <>
                 "be followed by name, not by what they ran; only a --full run learns all a " <>
                 "test covers: on the base, run mix juggernaut --full --max-mutants 1 (it " <>
                 "stops after one mutant, so it exits 1); in CI, run it at each release " <>
                 "tag, save the index (_build/juggernaut/coverage) keyed by the tag, and " <>
                 "have every other run restore the newest one and never save it"

      assert error.details == %{
               option: "require_index",
               tests: ["test/b_test.exs", "test/x_test.exs"]
             }

      assert {:error, %Error{type: :usage}} = Plan.resolve(config, scope, index: nil)

      known = known(dir, ["test/a_test.exs", "test/b_test.exs", "test/x_test.exs"])
      assert {:ok, plan} = Plan.resolve(config, scope, index: known)
      refute Map.has_key?(plan.scope, :followed_by_name)
    end

    # HOL-299 review H1: a test added since the base had no coverage to lose, so
    # require_index never refuses it and no run warns of it; with an index built at a
    # release tag, a pull request that adds tests passes, and says nothing of them.
    test "a test added since the base is followed by name, neither refused nor warned of",
         %{tmp_dir: dir} do
      config =
        repo(dir, [
          {"lib/a.ex", @a},
          {"lib/other.ex", @a},
          {"test/a_test.exs", "a"},
          {".juggernaut.exs", "[require_index: true]"}
        ])

      git!(dir, ["checkout", "-q", "-b", "work"])
      File.write!(Path.join(dir, "test/other_test.exs"), "other")
      File.mkdir_p!(Path.join(dir, "test/flows"))
      File.write!(Path.join(dir, "test/flows/checkout_test.exs"), "checkout")
      git!(dir, ["add", "."])
      git!(dir, ["-c", "user.email=t@t", "-c", "user.name=t", "commit", "-qm", "add"])
      scope = %{kind: :changed, ref: nil, files: []}

      for index <- [known(dir, ["test/a_test.exs"]), nil] do
        assert {:ok, plan} = Plan.resolve(config, scope, index: index)
        assert plan.files == [%{path: "lib/other.ex", lines: :all}]
        refute Map.has_key?(plan.scope, :followed_by_name)
        assert {:ok, %{warnings: []}} = Plan.inventory(plan, config, :gate)
      end

      # One that was at the base and changed beside them is still warned of, alone.
      File.write!(Path.join(dir, "test/a_test.exs"), "weakened")
      relaxed = %{config | require_index: false}
      assert {:ok, plan} = Plan.resolve(relaxed, scope, index: nil)
      assert plan.scope.followed_by_name == [%{test: "test/a_test.exs", sources: ["lib/a.ex"]}]
      assert Enum.map(plan.files, & &1.path) == ["lib/a.ex", "lib/other.ex"]
      File.write!(Path.join(dir, "test/a_test.exs"), "a")

      # Git does not say that they were added: they are warned of.
      git = fn
        ["diff", "--name-status" | _rest], _root -> {:ok, "X\0test/other_test.exs\0"}
        args, root -> Git.run(args, root)
      end

      assert {:ok, plan} = Plan.resolve(relaxed, scope, index: nil, git: git)

      assert plan.scope.followed_by_name == [
               %{test: "test/flows/checkout_test.exs", sources: []},
               %{test: "test/other_test.exs", sources: ["lib/other.ex"]}
             ]
    end

    # HOL-299 review H1: a renamed test whose old path the index knows is followed by the
    # old path's record, so its new path is neither refused nor warned of.
    test "a renamed test whose old path the index knows is followed by that record",
         %{tmp_dir: dir} do
      config =
        repo(dir, [
          {"lib/a.ex", @a},
          {"test/a_test.exs", "defmodule ATest do\n  use ExUnit.Case\nend\n"},
          {".juggernaut.exs", "[require_index: true]"}
        ])

      git!(dir, ["checkout", "-q", "-b", "work"])
      git!(dir, ["mv", "test/a_test.exs", "test/arith_test.exs"])
      git!(dir, ["-c", "user.email=t@t", "-c", "user.name=t", "commit", "-qm", "mv"])
      scope = %{kind: :changed, ref: nil, files: []}

      assert {:ok, plan} = Plan.resolve(config, scope, index: known(dir, ["test/a_test.exs"]))
      refute Map.has_key?(plan.scope, :followed_by_name)
      assert plan.files == [%{path: "lib/a.ex", lines: MapSet.new([2])}]
      assert {:ok, inventory} = Plan.inventory(plan, config, :gate)
      assert inventory.warnings == []

      # Its old path unknown too: the old path existed at the base, so it is refused. The
      # new one is no new test, so it is warned of as the old one is.
      assert {:error, %Error{type: :usage} = error} = Plan.resolve(config, scope, index: nil)
      assert error.details.tests == ["test/a_test.exs"]

      relaxed = %{config | require_index: false}
      assert {:ok, plan} = Plan.resolve(relaxed, scope, index: nil)

      assert plan.scope.followed_by_name == [
               %{test: "test/a_test.exs", sources: ["lib/a.ex"]},
               %{test: "test/arith_test.exs", sources: []}
             ]
    end

    # HOL-461: what the index has seen test/a_test.exs cover, and which of its contents
    # (by their text) a whole run under the rules of `dir` now probed.
    defp seen(dir, whole, functions, source \\ "lib/a.ex") do
      marks =
        Map.new(whole, fn {text, tests} ->
          {Index.content_hash(text), %{tests: tests, sources: [source]}}
        end)

      covered = %{source => Enum.map(functions, &Footprint.key(A, &1, 1))}
      whole = %{rules(dir) => marks}
      %Index{globals: "g", seen: %{"test/a_test.exs" => %{covered: covered, whole: whole}}}
    end

    defp messages(plan, config) do
      assert {:ok, %{warnings: warnings}} = Plan.inventory(plan, config, :gate)
      for %{code: :test_followed_by_name, message: message} <- warnings, do: message
    end

    # Review 0.6.0-461 B1: the index names functions by source file, so it follows a test
    # nowhere once its source file moved.
    test "a source file moved on the base since the index was built is no longer known",
         %{tmp_dir: dir} do
      config = repo(dir, [{"lib/a.ex", @a}, {"test/a_test.exs", "a"}])
      before = seen(dir, [{"a", :every_test}], [:g])
      File.mkdir_p!(Path.join(dir, "lib/math"))
      git!(dir, ["mv", "lib/a.ex", "lib/math/a.ex"])
      git!(dir, ["-c", "user.email=t@t", "-c", "user.name=t", "commit", "-qm", "move"])
      weaken!(dir, ["test/a_test.exs"])
      scope = %{kind: :changed, ref: nil, files: []}
      strict = %{config | require_index: true}

      assert {:error, error} = Plan.resolve(strict, scope, index: before)

      assert error.message =~
               "the changed test files test/a_test.exs (when the index was built it ran " <>
                 "lib/a.ex, gone since), which existed at the base"

      assert error.details.tests == ["test/a_test.exs"]
      parent = self()

      git = fn args, root ->
        send(parent, {:git, args})
        Git.run(args, root)
      end

      assert {:ok, plan} = Plan.resolve(config, scope, index: before, git: git)
      # Git tells the user of a file it cannot read, so it is not asked for one.
      refute_received {:git, ["cat-file" | _rest]}

      assert messages(plan, config) == [
               "the coverage index does not know the changed test test/a_test.exs (when the " <>
                 "index was built it ran lib/a.ex, gone since), and no source file has its " <>
                 "name, so code it covered at the base may not be followed"
             ]

      # Built again after the move, it is known, though it was seen to run the old path too.
      rebuilt = seen(dir, [{"a", :every_test}], [:g], "lib/math/a.ex")
      old = before.seen["test/a_test.exs"].covered
      rebuilt = update_in(rebuilt.seen["test/a_test.exs"].covered, &Map.merge(&1, old))
      assert {:ok, plan} = Plan.resolve(strict, scope, index: rebuilt)
      assert plan.files == [%{path: "lib/math/a.ex", lines: MapSet.new([4, 5, 6])}]
      refute Map.has_key?(plan.scope, :followed_by_name)
    end

    test "a source file moved or deleted on the branch leaves its test known", %{tmp_dir: dir} do
      config =
        repo(dir, [
          {"lib/a.ex", @a},
          {"test/a_test.exs", "a"},
          {".juggernaut.exs", "[require_index: true]"}
        ])

      index = seen(dir, [{"a", :every_test}], [:g])
      scope = %{kind: :changed, ref: nil, files: []}
      weaken!(dir, ["test/a_test.exs"])
      git!(dir, ["mv", "lib/a.ex", "lib/z.ex"])

      # The new path is a changed file, so it is planned whole.
      assert {:ok, plan} = Plan.resolve(config, scope, index: index)
      assert plan.files == [%{path: "lib/z.ex", lines: :all}]
      refute Map.has_key?(plan.scope, :followed_by_name)

      git!(dir, ["rm", "-qf", "lib/z.ex", "test/a_test.exs"])
      assert {:ok, plan} = Plan.resolve(config, scope, index: index)
      assert plan.files == []
      refute Map.has_key?(plan.scope, :followed_by_name)
    end

    # Review 0.6.0-461 B1.
    test "an index built under other rules knows no test; a branch that changes them is warned",
         %{tmp_dir: dir} do
      config = repo(dir, [{"lib/a.ex", @a}, {"test/a_test.exs", "a"}])
      index = seen(dir, [{"a", :every_test}], [:g])
      scope = %{kind: :changed, ref: nil, files: []}
      weaken!(dir, ["test/a_test.exs"])
      strict = &%{&1 | require_index: true}
      assert {:ok, _plan} = Plan.resolve(strict.(config), scope, index: index)

      # As after `exclude` changed on the base, or Juggernaut did.
      other = %{config | exclude: ["lib/never.ex"]}

      assert {:error, %Error{type: :usage} = error} =
               Plan.resolve(strict.(other), scope, index: index)

      assert error.message =~
               "the changed test files test/a_test.exs (the config or the Juggernaut version " <>
                 "has changed since the index was built), which existed at the base"

      assert {:ok, plan} = Plan.resolve(other, scope, index: index)

      assert plan.scope.followed_by_name == [
               %{test: "test/a_test.exs", sources: ["lib/a.ex"], new_rules: true}
             ]

      assert messages(plan, other) == [
               "the coverage index does not know the changed test test/a_test.exs (the config " <>
                 "or the Juggernaut version has changed since the index was built), so it is " <>
                 "followed by name: lib/a.ex, whole"
             ]

      # No index its base can have knows the rules this branch sets.
      for file <- [".juggernaut.exs", "mix.exs", "mix.lock"] do
        path = Path.join(dir, file)
        old = File.read(path)
        File.write!(path, "# changed\n%{}\n")
        git!(dir, ["add", file])
        assert {:ok, plan} = Plan.resolve(strict.(other), scope, index: index)
        assert [%{test: "test/a_test.exs"}] = plan.scope.followed_by_name
        git!(dir, ["reset", "-q"])

        case old do
          {:ok, content} -> File.write!(path, content)
          {:error, :enoent} -> File.rm!(path)
        end
      end

      assert {:error, %Error{type: :usage}} = Plan.resolve(strict.(other), scope, index: index)
    end

    test "a changed test is followed by all it was seen to cover, and refused when that is lost",
         %{tmp_dir: dir} do
      config =
        repo(dir, [
          {"lib/a.ex", @a},
          {"test/a_test.exs", "a"},
          {".juggernaut.exs", "[require_index: true]"}
        ])

      weaken!(dir, ["test/a_test.exs"])
      resolve = &Plan.resolve(&1, %{kind: :changed, ref: nil, files: []}, index: &2)

      # A whole run probed the base's content: nothing is guessed.
      known = seen(dir, [{"a", :every_test}, {"weakened", :every_test}], [:f, :g])
      assert {:ok, plan} = resolve.(config, known)
      assert plan.files == [%{path: "lib/a.ex", lines: MapSet.new([2, 4, 5, 6])}]
      refute Map.has_key?(plan.scope, :followed_by_name)

      # One probed another content, or the base's without some tests: followed by name too
      # and said, not refused.
      for whole <- [[{"mid", :every_test}, {"weakened", :every_test}], [{"a", :some_tests}]] do
        assert {:ok, plan} = resolve.(config, seen(dir, whole, [:g]))
        assert plan.files == [%{path: "lib/a.ex", lines: :all}]
        assert [%{test: "test/a_test.exs"}] = plan.scope.followed_by_name
      end

      # None did, or only of the changed content: as good as no index.
      relaxed = %{config | require_index: false}

      for whole <- [[], [{"weakened", :every_test}]] do
        assert {:error, %Error{details: %{tests: ["test/a_test.exs"]}}} =
                 resolve.(config, seen(dir, whole, [:g]))

        assert {:ok, plan} = resolve.(relaxed, seen(dir, whole, [:g]))
        assert [%{test: "test/a_test.exs"}] = plan.scope.followed_by_name
      end
    end

    test "the warning says when tests were excluded from the index", %{tmp_dir: dir} do
      config = repo(dir, [{"lib/a.ex", @a}, {"test/a_test.exs", "a"}])
      weaken!(dir, ["test/a_test.exs"])
      scope = %{kind: :changed, ref: nil, files: []}
      index = seen(dir, [{"a", :some_tests}], [:g])

      message = fn config ->
        # The index a run under this config left.
        under = &%{Config.mutant_rules(config) => &1[rules(dir)]}
        index = update_in(index.seen["test/a_test.exs"].whole, under)
        assert {:ok, plan} = Plan.resolve(config, scope, index: index)
        assert [message] = messages(plan, config)
        message
      end

      assert message.(config) ==
               "some tests of the changed test test/a_test.exs were excluded when the " <>
                 "coverage index was built, so it is followed by name too: lib/a.ex, whole"

      two = %{config | paths: ["lib", "gates"]}
      File.mkdir_p!(Path.join(dir, "gates"))
      File.write!(Path.join(dir, "gates/a.ex"), "defmodule Gates.A do\nend\n")
      assert message.(two) =~ "followed by name too: lib/a.ex, gates/a.ex, whole"
      File.rm!(Path.join(dir, "gates/a.ex"))

      git!(dir, ["mv", "lib/a.ex", "lib/z.ex"])

      assert message.(config) ==
               "some tests of the changed test test/a_test.exs were excluded when the " <>
                 "coverage index was built, and no source file has its name, so code only " <>
                 "they covered is not followed"
    end

    test "a base content git cannot read is not taken for a probed one", %{tmp_dir: dir} do
      config = repo(dir, [{"lib/a.ex", @a}, {"test/a_test.exs", "a"}])
      weaken!(dir, ["test/a_test.exs"])

      git = fn
        ["cat-file" | _rest], _root -> {:error, "a filter failed"}
        args, root -> Git.run(args, root)
      end

      opts = [git: git, index: seen(dir, [{"a", :every_test}], [:g])]
      assert {:ok, plan} = Plan.resolve(config, %{kind: :changed, ref: nil, files: []}, opts)
      assert [%{test: "test/a_test.exs"}] = plan.scope.followed_by_name
    end

    test "require_index leaves --since alone: it follows no tests", %{tmp_dir: dir} do
      config =
        repo(dir, [
          {"lib/a.ex", @a},
          {"test/a_test.exs", "a"},
          {".juggernaut.exs", "[require_index: true]"}
        ])

      weaken!(dir, ["test/a_test.exs"])

      assert {:ok, plan} =
               Plan.resolve(config, %{kind: :since, ref: "main", files: []}, index: nil)

      assert plan.files == []
      refute Map.has_key?(plan.scope, :followed_by_name)
    end
  end

  describe "--since through a fake git" do
    defp fake_git(diff, untracked) do
      fn
        ["merge-base" | _], _root -> {:ok, "base\n"}
        ["diff" | _], _root -> {:ok, diff}
        ["ls-files" | _], _root -> {:ok, Enum.join(untracked, <<0>>)}
      end
    end

    test "a file whose hunks touch no line, and files outside the scope, are left out",
         %{tmp_dir: dir} do
      config = project(dir, [{"lib/a.ex", @a}, {"lib/b.ex", @a}], ~S|[exclude: ["lib/b.ex"]]|)

      diff = """
      diff --git a/lib/a.ex b/lib/a.ex
      --- a/lib/a.ex
      +++ b/lib/a.ex
      @@ -3 +x @@
      -  x
      diff --git a/lib/b.ex b/lib/b.ex
      --- a/lib/b.ex
      +++ b/lib/b.ex
      @@ -5 +5 @@
      -x
      +y
      diff --git a/test/a_test.exs b/test/a_test.exs
      --- a/test/a_test.exs
      +++ b/test/a_test.exs
      @@ -1 +1 @@
      -x
      +y
      """

      git = fake_git(diff, ["lib/new.ex", "notes.txt"])
      File.write!(Path.join(dir, "lib/new.ex"), @a)

      assert {:ok, plan} = Plan.resolve(config, %{kind: :since, ref: "x", files: []}, git: git)

      # lib/a.ex has a hunk whose new side names no line.
      assert plan.files == [%{path: "lib/new.ex", lines: :all}]
    end

    test "an untracked file the diff also names is planned once, whole", %{tmp_dir: dir} do
      config = project(dir, [{"lib/a.ex", @a}])

      diff = """
      diff --git a/lib/a.ex b/lib/a.ex
      --- a/lib/a.ex
      +++ b/lib/a.ex
      @@ -5 +5 @@
      -x
      +y
      """

      git = fake_git(diff, ["lib/a.ex"])
      assert {:ok, plan} = Plan.resolve(config, %{kind: :since, ref: "x", files: []}, git: git)
      assert plan.files == [%{path: "lib/a.ex", lines: :all}]
    end
  end

  # HOL-212: a change that can weaken every test without changing a source or test file
  # widens the changed scope to the core.
  describe "--changed widens to the core" do
    @widening [
      "mix.exs",
      "mix.lock",
      ".juggernaut.exs",
      ".gates.exs",
      "config/config.exs",
      "test/support/fake.ex",
      "test/test_helper.exs",
      "test/fixtures/data.json"
    ]

    defp widen_repo(dir, juggernaut) do
      repo(
        dir,
        [
          {"lib/a.ex", @a},
          {"lib/b.ex", @a},
          {"lib/config/c.ex", @a},
          {"test/a_test.exs", "test"},
          {"testing/x.ex", "x"},
          {"README.md", "readme"},
          {".juggernaut.exs", juggernaut}
          | for(path <- @widening -- [".juggernaut.exs"], do: {path, "before"})
        ]
      )
    end

    defp change!(dir, path) do
      git!(dir, ["checkout", "-q", "-B", "work", "main"])
      File.write!(Path.join(dir, path), "after")
      git!(dir, ["-c", "user.email=t@t", "-c", "user.name=t", "commit", "-qam", path])
    end

    defp changed(config), do: Plan.resolve(config, %{kind: :changed, ref: "main", files: []})

    test "a change to test support, config, mix.exs, mix.lock, .juggernaut.exs or .gates.exs adds the core",
         %{tmp_dir: dir} do
      config = widen_repo(dir, ~S|[core: ["lib/b.ex"]]|)

      for path <- @widening do
        change!(dir, path)
        assert {:ok, plan} = changed(config)
        assert plan.files == [%{path: "lib/b.ex", lines: :all}], path

        assert plan.warnings == [
                 %{
                   code: :widened_to_core,
                   message:
                     "#{path} changed, so the changed scope adds the core: a change to test " <>
                       "support, config, mix.exs, mix.lock, .juggernaut.exs or .gates.exs " <>
                       "can weaken any test without changing a source or test file",
                   file: nil,
                   line: nil,
                   by: [path]
                 }
               ]
      end
    end

    test "a source, test or other file does not widen the scope", %{tmp_dir: dir} do
      config = widen_repo(dir, ~S|[core: ["lib/b.ex"]]|)

      for {path, files} <- [
            {"lib/a.ex", ["lib/a.ex"]},
            {"lib/config/c.ex", ["lib/config/c.ex"]},
            # Unknown to the coverage index: its conventional source file, whole.
            {"test/a_test.exs", ["lib/a.ex"]},
            {"testing/x.ex", []},
            {"README.md", []}
          ] do
        change!(dir, path)
        assert {:ok, plan} = changed(config)
        assert {paths(plan), plan.warnings} == {files, []}, path
      end
    end

    test "names every file that widened it, committed or untracked, in order",
         %{tmp_dir: dir} do
      config = widen_repo(dir, ~S|[core: ["lib/b.ex"]]|)
      git!(dir, ["checkout", "-q", "-B", "work", "main"])
      for path <- [".gates.exs", "mix.exs"], do: File.write!(Path.join(dir, path), "after")
      git!(dir, ["-c", "user.email=t@t", "-c", "user.name=t", "commit", "-qam", "two"])
      File.write!(Path.join(dir, "config/new.exs"), "untracked")
      File.write!(Path.join(dir, "lib/a.ex"), String.replace(@a, "x + 1", "x + 2"))

      assert {:ok, plan} = changed(config)
      assert paths(plan) == ["lib/a.ex", "lib/b.ex"]
      assert [%{code: :widened_to_core, message: message}] = plan.warnings
      assert message =~ ~r/\A\.gates\.exs, config\/new\.exs, mix\.exs changed, so /
    end

    test "under configured test paths, only their non-test files widen it", %{tmp_dir: dir} do
      config =
        repo(dir, [
          {"lib/a.ex", @a},
          {"lib/b.ex", @a},
          {"spec/a_test.exs", "test"},
          {"spec/support/fake.ex", "fake"},
          {"test/support/fake.ex", "fake"},
          {".juggernaut.exs", ~S|[core: ["lib/b.ex"], test_paths: ["spec/"]]|}
        ])

      change!(dir, "spec/support/fake.ex")
      assert {:ok, %{files: [%{path: "lib/b.ex"}], warnings: [_widened]}} = changed(config)

      change!(dir, "test/support/fake.ex")
      assert {:ok, %{files: [], warnings: []}} = changed(config)

      # Under any one of several test paths.
      config = %{config | test_paths: ["spec/", "test"]}
      assert {:ok, %{files: [%{path: "lib/b.ex"}], warnings: [_widened]}} = changed(config)
    end

    # F2 of the 0.6.0 review: `test_paths: :project` means the Mix project's test paths,
    # not `test`, and a path given as `./test` is the same path.
    test "test_paths :project reads the Mix project's; ./test is test", %{tmp_dir: dir} do
      config =
        repo(dir, [
          {"lib/b.ex", @a},
          {"spec/support/fake.ex", "fake"},
          {"test/support/fake.ex", "fake"},
          {".juggernaut.exs", ~S|[core: ["lib/b.ex"]]|}
        ])

      spec = %{config | project: %{config.project | test_paths: ["spec"]}}

      change!(dir, "spec/support/fake.ex")
      assert {:ok, %{files: [%{path: "lib/b.ex"}], warnings: [_widened]}} = changed(spec)
      assert {:ok, %{files: [], warnings: []}} = changed(config)

      change!(dir, "test/support/fake.ex")
      assert {:ok, %{files: [], warnings: []}} = changed(spec)

      dotted = %{config | test_paths: ["./test"]}
      assert {:ok, %{files: [%{path: "lib/b.ex"}], warnings: [_widened]}} = changed(dotted)
    end

    # F5 of the 0.6.0 review: the config Mix loads is the project's `config_path` and the
    # files it imports, wherever they are.
    test "the project's config_path and the files it imports widen it", %{tmp_dir: dir} do
      config =
        repo(dir, [
          {"lib/b.ex", @a},
          {"config/config.exs", "import Config\n"},
          {"conf/config.exs",
           ~S|import Config| <>
             "\n" <>
             ~S|import_config "../etc/shared.exs"| <>
             "\n" <> ~S|import_config "#{config_env()}.exs"| <> "\n"},
          {"conf/test.exs", "import Config\n"},
          {"etc/shared.exs", ~s|import Config\nimport_config "more.exs"\n|},
          {"etc/more.exs", "import Config\n"},
          {"etc/other.exs", "import Config\n"},
          {"lib/b.exs", "import Config\n"},
          {".juggernaut.exs", ~S|[core: ["lib/b.ex"]]|}
        ])

      config = %{config | project: %{config.project | config_path: "conf/config.exs"}}

      for path <- ["conf/config.exs", "conf/test.exs", "etc/shared.exs", "etc/more.exs"] do
        change!(dir, path)
        assert {:ok, %{files: [%{path: "lib/b.ex"}], warnings: [_widened]}} = changed(config)
      end

      for path <- ["config/config.exs", "etc/other.exs"] do
        change!(dir, path)
        assert {:ok, %{files: [], warnings: []}} = changed(config), path
      end
    end

    test "imports that cycle, or name ./ or ../ parts, are followed once, as git names them",
         %{tmp_dir: dir} do
      config =
        repo(dir, [
          {"lib/b.ex", @a},
          {"conf/config.exs",
           ~s|import_config "../etc/./a.exs"\nimport_config "../../out.exs"\n|},
          {"etc/a.exs",
           ~s|import_config "a.exs"\nimport_config "../conf/config.exs"\n| <>
             ~s|import_config "./b.exs"\n|},
          {"etc/b.exs", ~s|import_config "a.exs"\n|},
          {"etc/c.exs", "import Config\n"},
          {"out.exs", "import Config\n"},
          {".juggernaut.exs", ~S|[core: ["lib/b.ex"]]|}
        ])

      config = %{config | project: %{config.project | config_path: "conf/config.exs"}}

      for path <- ["etc/a.exs", "etc/b.exs"] do
        change!(dir, path)
        assert {:ok, %{files: [%{path: "lib/b.ex"}], warnings: [widened]}} = changed(config)
        assert widened.by == [path]
      end

      # `../../out.exs` from conf/ lies outside the root: no file in the repository.
      for path <- ["etc/c.exs", "out.exs"] do
        change!(dir, path)
        assert {:ok, %{files: [], warnings: []}} = changed(config), path
      end
    end

    # G1 of the 0.6.0 review (round 2): Mix reads a config_path written with `./` or as an
    # absolute path as well as a plain one, so the same files widen under each; and one
    # outside the project widens only on what it imports from inside it.
    test "a config_path written with ./, absolute or outside the project, and its imports",
         %{tmp_dir: dir} do
      outside = Path.join(Path.dirname(dir), Path.basename(dir) <> "-outside")
      File.mkdir_p!(outside)
      on_exit(fn -> File.rm_rf!(outside) end)

      File.write!(
        Path.join(outside, "config.exs"),
        ~s|import_config "#{Path.join(dir, "etc/shared.exs")}"\nimport_config "near.exs"\n|
      )

      File.write!(Path.join(outside, "near.exs"), "import Config\n")

      config =
        repo(dir, [
          {"lib/b.ex", @a},
          {"conf/config.exs", ~s|import Config\nimport_config "../etc/shared.exs"\n|},
          {"conf/test.exs", "import Config\n"},
          {"etc/shared.exs", ~s|import Config\nimport_config "./more.exs"\n|},
          {"etc/more.exs", "import Config\n"},
          {"etc/other.exs", "import Config\n"},
          {"config.exs", "import Config\n"},
          {".juggernaut.exs", ~S|[core: ["lib/b.ex"]]|}
        ])

      inside = ["conf/config.exs", "conf/test.exs", "etc/shared.exs", "etc/more.exs"]

      for {config_path, widening} <- [
            {"./conf/config.exs", inside},
            {"./conf/../conf/config.exs", inside},
            {Path.join(dir, "conf/config.exs"), inside},
            {Path.join(outside, "config.exs"), ["etc/shared.exs", "etc/more.exs"]}
          ] do
        config = %{config | project: %{config.project | config_path: config_path}}

        for path <- widening do
          change!(dir, path)

          assert {:ok, %{files: [%{path: "lib/b.ex"}], warnings: [%{by: [^path]}]}} =
                   changed(config),
                 "#{config_path}: #{path}"
        end

        for path <- ["etc/other.exs", "config.exs" | inside -- widening] do
          change!(dir, path)
          assert {:ok, %{files: [], warnings: []}} = changed(config), "#{config_path}: #{path}"
        end
      end

      # A root given relative to the working directory names the same files.
      relative = %{config | root: Path.relative_to(dir, File.cwd!(), force: true)}
      relative = %{relative | project: %{config.project | config_path: "./conf/config.exs"}}
      assert Path.type(relative.root) == :relative

      change!(dir, "etc/more.exs")

      assert {:ok, %{files: [%{path: "lib/b.ex"}], warnings: [%{by: ["etc/more.exs"]}]}} =
               changed(relative)
    end

    test "a config file that does not parse, or is missing, imports nothing", %{tmp_dir: dir} do
      config =
        repo(dir, [
          {"lib/b.ex", @a},
          {"config/config.exs", "import_config ("},
          {"config.exs", "import Config\n"},
          {"etc/shared.exs", "import Config\n"},
          {".juggernaut.exs", ~S|[core: ["lib/b.ex"]]|}
        ])

      change!(dir, "etc/shared.exs")
      assert {:ok, %{files: [], warnings: []}} = changed(config)

      missing = %{config | project: %{config.project | config_path: "none/config.exs"}}
      assert {:ok, %{files: [], warnings: []}} = changed(missing)

      # A config_path at the root widens on that file, not on every file beside it.
      root = %{config | project: %{config.project | config_path: "config.exs"}}
      assert {:ok, %{files: [], warnings: []}} = changed(root)
      change!(dir, "config.exs")
      assert {:ok, %{files: [%{path: "lib/b.ex"}], warnings: [_widened]}} = changed(root)
    end

    test "a core module pattern adds its clauses; under :warn a pattern that names nothing is left out",
         %{tmp_dir: dir} do
      config = widen_repo(dir, ~S|[core: [A, "lib/gone/**"], unmatched_core: :warn]|)
      change!(dir, "test/support/fake.ex")

      assert {:ok, plan} = changed(config)
      assert paths(plan) == ["lib/a.ex", "lib/b.ex", "lib/config/c.ex"]
      assert Enum.all?(plan.files, &(&1.lines == :all))
      assert [%{code: :widened_to_core}] = plan.warnings
    end

    # Review-0.6.0-e F3: by default (HOL-186) such a pattern is the config error, found
    # before the scope asks git anything, so no widening ever meets it.
    test "by default a pattern that names nothing stops the run before anything widens",
         %{tmp_dir: dir} do
      config = widen_repo(dir, ~S|[core: [A, "lib/gone/**"]]|)
      change!(dir, "test/support/fake.ex")
      git = fn args, _root -> flunk("git ran before the core check: #{inspect(args)}") end

      assert {:error, %Error{type: :config} = error} =
               Plan.resolve(config, %{kind: :changed, ref: "main", files: []}, git: git)

      assert error.details.patterns == ["lib/gone/**"]
    end

    test "with no core file to add, it warns that nothing was added", %{tmp_dir: dir} do
      for juggernaut <- ["[]", ~S|[core: ["lib/gone/**"], unmatched_core: :warn]|] do
        File.rm_rf!(Path.join(dir, ".git"))
        config = widen_repo(dir, juggernaut)
        change!(dir, "mix.exs")

        assert {:ok, plan} = changed(config)
        assert plan.files == []

        assert plan.warnings == [
                 %{
                   code: :not_widened,
                   message:
                     "mix.exs changed, which can weaken any test, but `core` names no source " <>
                       "file to add to the changed scope, so it tests nothing more: run " <>
                       "--full to test such a change",
                   file: nil,
                   line: nil,
                   by: ["mix.exs"]
                 }
               ]
      end
    end

    test "the inventory warns first of what widened the plan", %{tmp_dir: dir} do
      config = widen_repo(dir, ~S|[core: ["lib/b.ex", "lib/gone/**"], unmatched_core: :warn]|)
      change!(dir, "mix.exs")

      assert {:ok, plan} = changed(config)
      assert {:ok, inventory} = Plan.inventory(plan, config, :gate)
      assert [:widened_to_core, :unmatched_core] = Enum.map(inventory.warnings, & &1.code)
    end

    test "--since is never widened; with --core it has the core anyway", %{tmp_dir: dir} do
      config = widen_repo(dir, ~S|[core: ["lib/b.ex"]]|)
      change!(dir, "mix.exs")

      assert {:ok, %{files: [], warnings: []}} =
               Plan.resolve(config, %{kind: :since, ref: "main", files: []})

      assert {:ok, %{files: [%{path: "lib/b.ex"}], warnings: []}} =
               Plan.resolve(config, %{kind: :since, ref: "main", files: [], core: true})
    end
  end
end
