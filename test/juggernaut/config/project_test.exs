defmodule Juggernaut.Config.ProjectTest do
  @moduledoc """
  What `Juggernaut.Config.load/2` takes from the Mix project at the root: its test paths,
  which `test_paths: :project` means, and its `config_path` (F2 and F5 of the 0.6.0
  review, HOL-212). `Mix.Project.in_project/3` changes the working directory and the
  project stack, which are global, so these tests run serially.
  """
  use Juggernaut.UnitCase, async: false

  alias Juggernaut.CLI.ExitCode
  alias Juggernaut.CLI.Inputs
  alias Juggernaut.Config
  alias Juggernaut.Error

  @moduletag :tmp

  # A project of its own name each time: Mix caches a project by its app and file, and a
  # run that loads this file again (a mutation pool) must not get a module it purged.
  defp mix_project(dir, app, project) do
    app = :"#{app}_#{System.unique_integer([:positive])}"
    File.mkdir_p!(Path.join(dir, "lib"))

    File.write!(Path.join(dir, "mix.exs"), """
    defmodule #{Macro.camelize(Atom.to_string(app))}.MixProject do
      use Mix.Project
      def project, do: [app: #{inspect(app)}, version: "0.1.0"#{project}]
    end
    """)

    app
  end

  defp in_mix(dir, app, fun), do: Mix.Project.in_project(app, dir, fn _module -> fun.() end)

  defp load_in(dir, app), do: in_mix(dir, app, fn -> Config.load(dir, %{}) end)

  test "the Mix project at the root gives its test paths and config path", %{tmp_dir: dir} do
    app =
      mix_project(
        dir,
        :jg_spec_demo,
        ~S|, test_paths: ["spec", "./more/"], config_path: "conf/config.exs"|
      )

    assert {:ok, config} = load_in(dir, app)
    assert config.test_paths == :project
    assert config.project == %{test_paths: ["spec", "./more/"], config_path: "conf/config.exs"}
    assert Config.test_paths(config) == ["spec", "more"]
    assert Config.test_paths(%{config | test_paths: ["./test/", "spec"]}) == ["test", "spec"]
  end

  test "Mix's defaults when the project sets neither", %{tmp_dir: dir} do
    app = mix_project(dir, :jg_default_demo, "")
    assert {:ok, config} = load_in(dir, app)
    assert config.project == %{test_paths: ["test"], config_path: "config/config.exs"}
  end

  test "Mix's defaults for a root that is not the current Mix project", %{tmp_dir: dir} do
    mix_project(dir, :jg_other_demo, ~S|, test_paths: ["spec"]|)
    assert {:ok, config} = Config.load(dir, %{})
    assert config.project == %{test_paths: ["test"], config_path: "config/config.exs"}
    assert Config.test_paths(config) == ["test"]
  end

  test "Mix's defaults for another root while a Mix project is current", %{tmp_dir: dir} do
    spec = Path.join(dir, "spec_project")
    other = Path.join(dir, "other")
    app = mix_project(spec, :jg_current_demo, ~S|, test_paths: ["spec"], config_path: "c/c.exs"|)
    File.mkdir_p!(Path.join(other, "lib"))

    assert {:ok, config} =
             in_mix(spec, app, fn -> Config.load(other, %{}) end)

    assert config.project == %{test_paths: ["test"], config_path: "config/config.exs"}
  end

  # HOL-594: a run in an umbrella root worked on 0.5.2 once it named its apps' code and tests.
  test "an umbrella root whose paths exist loads; a missing one says what works, exit 2",
       %{tmp_dir: dir} do
    app =
      mix_project(dir, :jg_umbrella_demo, ~S|, apps_path: "apps", test_paths: ["apps/a/test"]|)

    File.mkdir_p!(Path.join(dir, "apps/a/lib"))
    File.write!(Path.join(dir, ".juggernaut.exs"), ~s([paths: ["apps/a/lib"]]))

    assert {:ok, %{paths: ["apps/a/lib"]}} = load_in(dir, app)

    File.rm_rf!(Path.join(dir, "lib"))

    # Paths named in .juggernaut.exs: the message names it.
    File.write!(Path.join(dir, ".juggernaut.exs"), ~s([paths: ["lib"]]))
    assert {:error, %Error{type: :config} = error} = load_in(dir, app)

    assert error.message =~
             ~s(.juggernaut.exs: :paths entry "lib" does not exist, and this is an umbrella root)

    # The default paths, with no .juggernaut.exs: the message names the default.
    File.rm!(Path.join(dir, ".juggernaut.exs"))
    assert {:error, %Error{type: :config} = error} = load_in(dir, app)
    assert ExitCode.of(error) == 2

    assert error.message =~
             ~s(the default :paths entry "lib" does not exist, and this is an umbrella root)

    refute error.message =~ ".juggernaut.exs:"
    refute error.details[:file]
    assert error.message =~ ~s(paths in .juggernaut.exs (paths: ["apps/my_app/lib"]\))
    assert error.message =~ ~s(test_paths in the root mix.exs (test_paths: ["apps/my_app/test"]\))

    # Elsewhere the message is the old one, naming where the paths came from: here a
    # .juggernaut.exs that does not set them.
    plain = Path.join(dir, "plain")
    app = mix_project(plain, :jg_no_lib_demo, "")
    File.rm_rf!(Path.join(plain, "lib"))
    File.write!(Path.join(plain, ".juggernaut.exs"), "[plan_limit: 500]")
    assert {:error, %Error{} = error} = load_in(plain, app)
    assert error.message == ~s(the default :paths entry "lib" does not exist)
    refute error.message =~ "umbrella"
  end

  test "the CLI's test files under :project are the Mix project's", %{tmp_dir: dir} do
    app = mix_project(dir, :jg_files_demo, ~S|, test_paths: ["spec"]|)

    for file <- ["spec/a_test.exs", "spec/sub/b_test.exs", "spec/support.ex", "test/c_test.exs"] do
      path = Path.join(dir, file)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, "")
    end

    assert in_mix(dir, app, fn -> Inputs.test_files(dir, :project) end) == [
             "spec/a_test.exs",
             "spec/sub/b_test.exs"
           ]
  end
end
