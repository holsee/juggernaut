defmodule Juggernaut.Plan.TestedTest do
  @moduledoc """
  The code the changed test files cover (`Juggernaut.Plan.Tested`, HOL-138), unit by unit.
  `Juggernaut.PlanTest` and `Mix.Tasks.JuggernautTestedRunTest` cover it through the plan.
  """
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Cache.Footprint
  alias Juggernaut.Config
  alias Juggernaut.Coverage.Index
  alias Juggernaut.Plan.Tested

  @moduletag :tmp

  @source """
  defmodule A do
    def f(x), do: x + 1

    def g(x) do
      x * 2
    end
  end
  """

  describe "test_files/2" do
    test "keeps the *_test.exs files under a test path, given with or without a slash" do
      changed = [
        "test/a_test.exs",
        "test/support/helper.ex",
        "test/support/case_test.ex",
        "lib/a_test.exs",
        "test2/b_test.exs",
        "spec/c_test.exs"
      ]

      assert Tested.test_files(changed, ["test/"]) == ["test/a_test.exs"]
      assert Tested.test_files(changed, ["test"]) == ["test/a_test.exs"]

      assert Tested.test_files(changed, ["test", "spec"]) == [
               "test/a_test.exs",
               "spec/c_test.exs"
             ]

      assert Tested.test_files(changed, []) == []
    end
  end

  defp config(dir, paths), do: struct(Config, root: dir, paths: paths)

  defp write!(dir, file, content) do
    path = Path.join(dir, file)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
  end

  defp keep_all(_source), do: true

  describe "files/5 without an index" do
    test "a test file gives its conventional source under each path, whole", %{tmp_dir: dir} do
      plans =
        Tested.files(
          ["test/a/b_test.exs"],
          config(dir, ["lib/", "src"]),
          ["test/"],
          nil,
          &keep_all/1
        )

      assert plans == [%{path: "lib/a/b.ex", lines: :all}, %{path: "src/a/b.ex", lines: :all}]
    end

    # notbrain's layout (HOL-193): `test/gates/` mirrors the `gates` root, name included,
    # so `test/gates/config_test.exs` tests `gates/config.ex`, not `gates/gates/config.ex`.
    test "a test dir that mirrors a path by its name gives that path's file", %{tmp_dir: dir} do
      config = config(dir, ["lib", "credo", "gates/"])
      exists? = &(&1 in ["gates/config.ex", "credo/check.ex", "lib/a/b.ex"])

      assert Tested.files(["test/gates/config_test.exs"], config, ["test"], nil, exists?) ==
               [%{path: "gates/config.ex", lines: :all}]

      assert Tested.files(["test/credo/check_test.exs"], config, ["test"], nil, exists?) ==
               [%{path: "credo/check.ex", lines: :all}]

      assert Tested.files(["test/a/b_test.exs"], config, ["test"], nil, exists?) ==
               [%{path: "lib/a/b.ex", lines: :all}]
    end

    test "the mirror by name comes with the candidates under each path", %{tmp_dir: dir} do
      plans =
        Tested.files(
          ["test/gates/config_test.exs"],
          config(dir, ["lib", "gates"]),
          ["test"],
          nil,
          &keep_all/1
        )

      assert Enum.sort_by(plans, & &1.path) == [
               %{path: "gates/config.ex", lines: :all},
               %{path: "gates/gates/config.ex", lines: :all},
               %{path: "lib/gates/config.ex", lines: :all}
             ]
    end

    test "a test file outside the test paths gives nothing", %{tmp_dir: dir} do
      assert Tested.files(["other/b_test.exs"], config(dir, ["lib"]), ["test"], nil, &keep_all/1) ==
               []
    end

    test "a source keep? refuses is left out", %{tmp_dir: dir} do
      keep? = &(&1 == "src/a.ex")

      assert Tested.files(["test/a_test.exs"], config(dir, ["lib", "src"]), ["test"], nil, keep?) ==
               [%{path: "src/a.ex", lines: :all}]
    end
  end

  describe "files/5 with an index" do
    defp index(records), do: struct(Index, files: records, globals: "g", key_sets: %{})

    test "the functions a test ran, as the lines of their clauses now", %{tmp_dir: dir} do
      write!(dir, "lib/a.ex", @source)

      index =
        index(%{
          "test/a_test.exs" => %{hit_functions: %{"lib/a.ex" => [Footprint.key(A, :g, 1)]}}
        })

      assert Tested.files(["test/a_test.exs"], config(dir, ["lib"]), ["test"], index, &keep_all/1) ==
               [%{path: "lib/a.ex", lines: MapSet.new(4..6)}]
    end

    test "a function no longer in the source plans nothing", %{tmp_dir: dir} do
      write!(dir, "lib/a.ex", @source)

      index =
        index(%{
          "test/a_test.exs" => %{hit_functions: %{"lib/a.ex" => [Footprint.key(A, :gone, 0)]}}
        })

      assert Tested.files(["test/a_test.exs"], config(dir, ["lib"]), ["test"], index, &keep_all/1) ==
               []
    end

    test "a source that does not parse, or is gone, is taken whole", %{tmp_dir: dir} do
      write!(dir, "lib/bad.ex", "defmodule Bad do\n  def f(, do: 1\nend\n")

      index =
        index(%{
          "test/a_test.exs" => %{
            hit_functions: %{
              "lib/bad.ex" => [Footprint.key(Bad, :f, 1)],
              "lib/gone.ex" => [Footprint.key(Gone, :f, 0)]
            }
          }
        })

      plans =
        Tested.files(["test/a_test.exs"], config(dir, ["lib"]), ["test"], index, &keep_all/1)

      assert Enum.sort_by(plans, & &1.path) == [
               %{path: "lib/bad.ex", lines: :all},
               %{path: "lib/gone.ex", lines: :all}
             ]
    end

    test "an older record without functions gives its sources whole", %{tmp_dir: dir} do
      index = index(%{"test/a_test.exs" => %{hit_sources: ["lib/a.ex"]}})

      assert Tested.files(["test/a_test.exs"], config(dir, ["lib"]), ["test"], index, &keep_all/1) ==
               [%{path: "lib/a.ex", lines: :all}]
    end
  end
end
