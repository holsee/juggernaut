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

  test "an umbrella root is refused, exit 2, with what to do instead", %{tmp_dir: dir} do
    # With and without lib/: the refusal comes before the check of the paths.
    for paths? <- [true, false] do
      root = Path.join(dir, "umbrella_#{paths?}")
      app = mix_project(root, :jg_umbrella_demo, ~S|, apps_path: "apps"|)
      unless paths?, do: File.rm_rf!(Path.join(root, "lib"))

      assert {:error, %Error{type: :config} = error} = load_in(root, app)
      assert ExitCode.of(error) == 2
      assert error.message =~ "umbrella projects are not supported"
      assert error.message =~ "in one app of the umbrella does not work yet"
      assert error.message =~ "in a Mix project of its own"
    end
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
