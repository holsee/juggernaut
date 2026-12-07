defmodule Mix.Tasks.Juggernaut.InstallTest do
  use Juggernaut.UnitCase, async: true

  import Igniter.Test

  alias Igniter.Project.Deps
  alias Juggernaut.Install
  alias Mix.Tasks.Juggernaut.Install, as: Task

  defp install(igniter, argv \\ []), do: Igniter.compose_task(igniter, "juggernaut.install", argv)

  @mix_exs """
  defmodule Test.MixProject do
    use Mix.Project
    def project, do: [app: :test, version: "0.1.0", deps: []]
  end
  """

  # A project whose files are on disk but not yet loaded into the igniter, as in a real
  # run (`test_project/1` loads every file up front): the installer must find its test
  # files itself. Only `mix.exs` and `files` exist.
  defp unloaded_project(files) do
    Igniter.new()
    |> Igniter.assign(:test_mode?, true)
    |> Igniter.assign(:test_files, Map.put(files, "mix.exs", @mix_exs))
  end

  defp notices(igniter), do: igniter.notices

  test "mix help names every Ecto raw call the installer writes, and only those" do
    {:docs_v1, _, _, _, %{"en" => doc}, _, _} = Code.fetch_docs(Mix.Tasks.Juggernaut.Install)
    [_, ecto] = Regex.run(~r/`ecto_sql`, `raw_calls` (.*?)\(compile-time macros/s, doc)
    named = for [_, name] <- Regex.scan(~r/`(\w+)`/, ecto), do: String.to_atom(name)
    assert named == Install.ecto_raw_calls() |> Enum.map(&elem(&1, 1)) |> Enum.uniq()
  end

  test "the install example names the agent guidance" do
    assert Mix.Tasks.Juggernaut.Install.info([], nil).example ==
             "mix igniter.install juggernaut --agents"
  end

  test "without --from-mutare an existing .mutare.exs is not converted" do
    mutare = "[call_routes: [{Ecto.Query, :from, :raw}]]\n"

    test_project(files: %{".mutare.exs" => mutare})
    |> install()
    |> assert_creates(".juggernaut.exs", Install.config_file())
  end

  test "a project with no .gitignore gets one holding only the run data directory" do
    unloaded_project(%{})
    |> install()
    |> assert_creates(".gitignore", "# Juggernaut run data.\n/_build/juggernaut/\n")
  end

  test "tags outside the test files do not count" do
    files = %{
      "lib/tagged.ex" => "# @moduletag :external\n",
      "test/support/case.ex" => "# @moduletag :db\n",
      "bench/load_test.exs" => "# @moduletag :network\n"
    }

    igniter = test_project(files: files) |> install()
    assert_creates(igniter, ".juggernaut.exs", Install.config_file())
    refute Enum.any?(notices(igniter), &(&1 =~ "test_lanes"))
  end

  test "test files tagged only :integration need no notice" do
    igniter =
      test_project(
        files: %{"test/api_test.exs" => "defmodule ApiTest do\n  @tag :integration\nend\n"}
      )
      |> install()

    assert_creates(igniter, ".juggernaut.exs", Install.config_file())
    refute Enum.any?(notices(igniter), &(&1 =~ "test_lanes"))
  end

  test "test files with no integration tags need no notice" do
    refute test_project() |> install() |> notices() |> Enum.any?(&(&1 =~ "test_lanes"))
  end

  test "creates .juggernaut.exs with the defaults" do
    test_project()
    |> install()
    |> assert_creates(".juggernaut.exs", Install.config_file())
  end

  test "leaves .gitignore alone when _build is already ignored" do
    test_project()
    |> install()
    |> assert_unchanged(".gitignore")
  end

  test "appends the run data directory to a .gitignore that does not ignore _build" do
    test_project(files: %{".gitignore" => "/deps/\n"})
    |> install()
    |> assert_has_patch(".gitignore", """
    1 1   |/deps/
    2 2   |
      3 + |# Juggernaut run data.
      4 + |/_build/juggernaut/
      5 + |
    """)
  end

  test "is idempotent: a second run changes nothing" do
    test_project(files: %{".gitignore" => "/deps/\n"})
    |> install(["--agents"])
    |> apply_igniter!()
    |> install(["--agents"])
    |> assert_unchanged()
  end

  test "keeps an existing .juggernaut.exs and shows the recommended contents" do
    test_project(files: %{".juggernaut.exs" => "[workers: 2]\n"})
    |> install()
    |> assert_unchanged(".juggernaut.exs")
    |> assert_has_notice(&(&1 =~ ".juggernaut.exs already exists and was kept"))
  end

  test "an Ecto project gets the Ecto raw calls" do
    test_project()
    |> Deps.add_dep({:ecto_sql, "~> 3.10"})
    |> apply_igniter!()
    |> install()
    |> assert_creates(".juggernaut.exs", Install.config_file(ecto?: true))
  end

  test "the integration tags the test files set join the integration lane, with a notice" do
    files = %{
      "test/api_test.exs" =>
        "defmodule ApiTest do\n  use ExUnit.Case\n  @moduletag :external\nend\n",
      "test/repo_test.exs" => "defmodule RepoTest do\n  use ExUnit.Case\n  @tag :db\nend\n"
    }

    test_project(files: files)
    |> install()
    |> assert_creates(".juggernaut.exs", Install.config_file(integration_tags: [:db, :external]))
    |> assert_has_notice(
      &(&1 ==
          "test_lanes: the test files tag integration tests with :db, :external; " <>
            "those tests run only for the mutants the unit tests leave alive")
    )
  end

  describe "--agents" do
    test "creates AGENTS.md with the section" do
      test_project()
      |> install(["--agents"])
      |> assert_creates("AGENTS.md", Install.agents_section() <> "\n")
    end

    test "appends to an existing AGENTS.md and replaces an outdated section in place" do
      outdated =
        "# Rules\n\n" <>
          File.read!("lib/juggernaut/install/sections/0.1.0.md") <> "\n\nMore.\n"

      igniter = test_project(files: %{"AGENTS.md" => outdated}) |> install(["--agents"])

      assert_has_patch(igniter, "AGENTS.md", """
      3 3   |<!-- juggernaut:start -->
      """)

      assert apply_igniter!(igniter).assigns.test_files["AGENTS.md"] ==
               "# Rules\n\n" <> Install.agents_section() <> "\n\nMore.\n"
    end

    # L1 of the 0.5.2 review: an Igniter issue blocks every write and exits 0, so a refusal
    # is a warning instead: AGENTS.md is left as it was and the skill is still written. The
    # task itself then exits 2 (`Install.halt_if_refused/2`).
    test "refuses a section holding text it did not write: warns, keeps it, writes the skill" do
      edited = "# Rules\n\n<!-- juggernaut:start -->\nold advice\n<!-- juggernaut:end -->\n"

      igniter = test_project(files: %{"AGENTS.md" => edited}) |> install(["--agents"])
      assert {:ok, applied, %{warnings: warnings, tasks: []}} = apply_igniter(igniter)
      assert warnings == ["AGENTS.md: " <> Install.agents_refusal({:edited, ["old advice"]})]
      assert applied.assigns.test_files["AGENTS.md"] == edited
      assert_unchanged(igniter, "AGENTS.md")
      assert_creates(igniter, Install.skill_path(), Install.skill())
    end

    # Run by another task (`mix igniter.install juggernaut --agents`), this task's run/1
    # is not called, so a task queued after the writes exits non-zero instead.
    test "under another installer, a refusal queues the task that exits after the writes" do
      edited = "# Rules\n\n<!-- juggernaut:start -->\nold advice\n<!-- juggernaut:end -->\n"

      igniter =
        test_project(files: %{"AGENTS.md" => edited})
        |> Map.put(:task, "igniter.install")
        |> install(["--agents"])

      assert {:ok, _applied, %{tasks: [{"juggernaut.install.refused", []}]}} =
               apply_igniter(igniter)

      assert {:ok, _applied, %{tasks: []}} =
               test_project()
               |> Map.put(:task, "igniter.install")
               |> install(["--agents"])
               |> apply_igniter()
    end

    test "without --agents AGENTS.md is not touched" do
      test_project(files: %{"AGENTS.md" => "# Rules\n"})
      |> install()
      |> assert_unchanged("AGENTS.md")
    end

    test "writes the agent skill, and an outdated one again" do
      test_project()
      |> install(["--agents"])
      |> assert_creates(Install.skill_path(), File.read!("skills/juggernaut/SKILL.md"))

      outdated = test_project(files: %{Install.skill_path() => "old skill
"})
      igniter = install(outdated, ["--agents"]) |> apply_igniter!()
      assert igniter.assigns.test_files[Install.skill_path()] == Install.skill()
    end

    test "a current skill is left alone" do
      test_project(files: %{Install.skill_path() => Install.skill()})
      |> install(["--agents"])
      |> assert_unchanged(Install.skill_path())
    end

    test "without --agents no skill is written" do
      igniter = test_project() |> install() |> apply_igniter!()
      refute Map.has_key?(igniter.assigns.test_files, Install.skill_path())
    end
  end

  # What run/1 does once Igniter has written: exits 2 when --agents left AGENTS.md
  # refused. run/1 itself is tested in juggernaut_install_run_test.exs (:harness).
  describe "halt_if_refused/3" do
    @describetag :tmp

    @edited "# Rules\n\n<!-- juggernaut:start -->\nmine\n<!-- juggernaut:end -->\n"

    test "with --agents, exits 2 over a refused AGENTS.md and says why", %{tmp_dir: root} do
      File.write!(Path.join(root, "AGENTS.md"), @edited)

      assert catch_exit(Task.halt_if_refused(["--yes", "--agents"], root, Mix.Shell.Process)) ==
               {:shutdown, 2}

      assert_received {:mix_shell, :error, ["AGENTS.md: not changed" <> _]}
    end

    test "with --agents, returns :ok when AGENTS.md was written", %{tmp_dir: root} do
      File.write!(Path.join(root, "AGENTS.md"), "# Rules\n\n" <> Install.agents_section() <> "\n")
      assert Task.halt_if_refused(["--agents"], root, Mix.Shell.Process) == :ok
      refute_received {:mix_shell, :error, _}
    end

    test "without --agents, AGENTS.md is not looked at", %{tmp_dir: root} do
      File.write!(Path.join(root, "AGENTS.md"), @edited)

      for argv <- [[], ["--yes"], ["--agent"], ["agents"]],
          do: assert(Task.halt_if_refused(argv, root, Mix.Shell.Process) == :ok)

      refute_received {:mix_shell, :error, _}
    end
  end

  describe "--from-mutare" do
    test "writes the converted config, with .mutare.exs on disk and unchanged" do
      mutare = "[call_routes: [{Ecto.Query, :from, :raw}]]\n"

      igniter =
        test_project(files: %{".mutare.exs" => mutare})
        |> install(["--from-mutare"])
        |> apply_igniter!()

      written = igniter.assigns.test_files[".juggernaut.exs"]
      assert written =~ "raw_calls: [{Ecto.Query, :from}]"
      assert_unchanged(igniter, ".mutare.exs")
    end

    test "converts notbot's three Ecto routes" do
      mutare = """
      [
        call_routes: [
          {Ecto.Query, :from, :raw},
          {Ecto.Schema, :schema, :raw},
          {Ecto.Schema, :embedded_schema, :raw}
        ]
      ]
      """

      test_project(files: %{".mutare.exs" => mutare})
      |> install(["--from-mutare"])
      |> assert_has_notice(
        &(&1 =~ "call route {Ecto.Query, :from, :raw} became {Ecto.Query, :from}, which mutates")
      )
      |> assert_creates(
        ".juggernaut.exs",
        Install.config_file(
          raw_calls: [
            {Ecto.Query, :from},
            {Ecto.Schema, :schema},
            {Ecto.Schema, :embedded_schema}
          ],
          skip_calls: []
        )
      )
    end

    test "warns about routes it cannot convert" do
      mutare = "[call_routes: [{Phoenix.Router, :get, :hosted}, {Mixpanel, :track, 3, :skip}]]\n"

      test_project(files: %{".mutare.exs" => mutare})
      |> install(["--from-mutare"])
      |> assert_has_warning(&(&1 =~ "{Phoenix.Router, :get, :hosted} uses :hosted"))
      |> assert_creates(
        ".juggernaut.exs",
        Install.config_file(skip_calls: [{Mixpanel, :track, 3}])
      )
    end

    test "warns when there is no .mutare.exs, or it does not evaluate" do
      test_project()
      |> install(["--from-mutare"])
      |> assert_has_warning("--from-mutare: no .mutare.exs found; nothing converted")

      test_project(files: %{".mutare.exs" => "[call_routes: "})
      |> install(["--from-mutare"])
      |> assert_has_warning(&(&1 =~ ".mutare.exs: could not evaluate"))
    end
  end

  test "declares how igniter.install adds the dependency" do
    info = Mix.Tasks.Juggernaut.Install.info([], nil)
    assert info.only == [:dev, :test]
    assert info.dep_opts == [runtime: false]
    assert info.schema == [agents: :boolean, from_mutare: :boolean]
  end
end
