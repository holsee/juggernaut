defmodule Mix.Tasks.Juggernaut.InstallTest do
  use Juggernaut.UnitCase, async: true

  import Igniter.Test

  alias Igniter.Project.Deps
  alias Juggernaut.Install

  defp install(igniter, argv \\ []), do: Igniter.compose_task(igniter, "juggernaut.install", argv)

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
      &(&1 =~ "test_lanes: the test files tag integration tests with :db, :external")
    )
  end

  describe "--agents" do
    test "creates AGENTS.md with the section" do
      test_project()
      |> install(["--agents"])
      |> assert_creates("AGENTS.md", Install.agents(nil))
    end

    test "appends to an existing AGENTS.md and replaces an outdated section in place" do
      outdated =
        "# Rules\n\n<!-- juggernaut:start -->\nold advice\n<!-- juggernaut:end -->\n\nMore.\n"

      igniter = test_project(files: %{"AGENTS.md" => outdated}) |> install(["--agents"])

      assert_has_patch(igniter, "AGENTS.md", """
      3 3   |<!-- juggernaut:start -->
      4   - |old advice
        4 + |## Mutation testing (Juggernaut)
      """)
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
      |> assert_creates(
        ".juggernaut.exs",
        Install.config_file(raw_calls: Install.ecto_raw_calls(), skip_calls: [])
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
