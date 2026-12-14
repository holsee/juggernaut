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

  # Tests the index says nothing of, and tests it knows, which covered `covered`.
  defp unknown(tests), do: Map.new(tests, &{&1, %{how: :unknown, covered: %{}}})
  defp known(test, covered), do: %{test => %{how: :known, covered: covered}}

  describe "files/5 for a test the index does not know" do
    test "a test file gives its conventional source under each path, whole", %{tmp_dir: dir} do
      plans =
        Tested.files(
          ["test/a/b_test.exs"],
          config(dir, ["lib/", "src"]),
          ["test/"],
          unknown(["test/a/b_test.exs"]),
          &keep_all/1
        )

      assert plans == [%{path: "lib/a/b.ex", lines: :all}, %{path: "src/a/b.ex", lines: :all}]
    end

    # notbrain's layout (HOL-193): `test/gates/` mirrors the `gates` root, name included,
    # so `test/gates/config_test.exs` tests `gates/config.ex`, not `gates/gates/config.ex`.
    test "a test dir that mirrors a path by its name gives that path's file", %{tmp_dir: dir} do
      config = config(dir, ["lib", "credo", "gates/"])
      exists? = &(&1 in ["gates/config.ex", "credo/check.ex", "lib/a/b.ex"])

      for {test, source} <- [
            {"test/gates/config_test.exs", "gates/config.ex"},
            {"test/credo/check_test.exs", "credo/check.ex"},
            {"test/a/b_test.exs", "lib/a/b.ex"}
          ] do
        assert Tested.files([test], config, ["test"], unknown([test]), exists?) ==
                 [%{path: source, lines: :all}]
      end
    end

    test "the mirror by name comes with the candidates under each path", %{tmp_dir: dir} do
      plans =
        Tested.files(
          ["test/gates/config_test.exs"],
          config(dir, ["lib", "gates"]),
          ["test"],
          unknown(["test/gates/config_test.exs"]),
          &keep_all/1
        )

      assert Enum.sort_by(plans, & &1.path) == [
               %{path: "gates/config.ex", lines: :all},
               %{path: "gates/gates/config.ex", lines: :all},
               %{path: "lib/gates/config.ex", lines: :all}
             ]
    end

    test "a test file outside the test paths gives nothing", %{tmp_dir: dir} do
      tests = ["other/b_test.exs"]
      config = config(dir, ["lib"])
      assert Tested.files(tests, config, ["test"], unknown(tests), &keep_all/1) == []
    end

    test "a source keep? refuses is left out", %{tmp_dir: dir} do
      keep? = &(&1 == "src/a.ex")

      tests = ["test/a_test.exs"]

      assert Tested.files(tests, config(dir, ["lib", "src"]), ["test"], unknown(tests), keep?) ==
               [%{path: "src/a.ex", lines: :all}]
    end
  end

  describe "files/5 for a test the index knows" do
    test "the functions a test ran, as the lines of their clauses now", %{tmp_dir: dir} do
      write!(dir, "lib/a.ex", @source)

      index = known("test/a_test.exs", %{"lib/a.ex" => [Footprint.key(A, :g, 1)]})

      assert Tested.files(["test/a_test.exs"], config(dir, ["lib"]), ["test"], index, &keep_all/1) ==
               [%{path: "lib/a.ex", lines: MapSet.new(4..6)}]
    end

    test "a function no longer in the source plans nothing", %{tmp_dir: dir} do
      write!(dir, "lib/a.ex", @source)

      index = known("test/a_test.exs", %{"lib/a.ex" => [Footprint.key(A, :gone, 0)]})

      assert Tested.files(["test/a_test.exs"], config(dir, ["lib"]), ["test"], index, &keep_all/1) ==
               []
    end

    test "a source that does not parse, or is gone, is taken whole", %{tmp_dir: dir} do
      write!(dir, "lib/bad.ex", "defmodule Bad do\n  def f(, do: 1\nend\n")

      index =
        known("test/a_test.exs", %{
          "lib/bad.ex" => [Footprint.key(Bad, :f, 1)],
          "lib/gone.ex" => [Footprint.key(Gone, :f, 0)]
        })

      plans =
        Tested.files(["test/a_test.exs"], config(dir, ["lib"]), ["test"], index, &keep_all/1)

      assert Enum.sort_by(plans, & &1.path) == [
               %{path: "lib/bad.ex", lines: :all},
               %{path: "lib/gone.ex", lines: :all}
             ]
    end

    test "a content known only by its sources gives them whole", %{tmp_dir: dir} do
      index = known("test/a_test.exs", %{"lib/a.ex" => :all})

      assert Tested.files(["test/a_test.exs"], config(dir, ["lib"]), ["test"], index, &keep_all/1) ==
               [%{path: "lib/a.ex", lines: :all}]
    end

    test "a test whose content at the base is not known is followed by name too",
         %{tmp_dir: dir} do
      write!(dir, "lib/a.ex", @source)
      covered = %{"lib/a.ex" => [Footprint.key(A, :f, 1)]}

      for how <- [:excluded, :older, :unknown] do
        knowledge = %{"test/b_test.exs" => %{how: how, covered: covered}}

        plans =
          Tested.files(
            ["test/b_test.exs"],
            config(dir, ["lib"]),
            ["test"],
            knowledge,
            fn _source ->
              true
            end
          )

        assert Enum.sort_by(plans, & &1.path) == [
                 %{path: "lib/a.ex", lines: MapSet.new([2])},
                 %{path: "lib/b.ex", lines: :all}
               ]
      end
    end
  end

  # HOL-461: what the index says of a changed test, by the contents of it that a whole run
  # probed.
  describe "knowledge/4" do
    @covered %{"lib/a.ex" => ["A|f/1"]}
    @test_file "test/a_test.exs"

    # An index whose whole runs under `rules` probed `whole` (each content with every test,
    # or some), running `sources`.
    defp seen(whole, sources \\ [], rules \\ "rules") do
      marks = Map.new(whole, fn {hash, tests} -> {hash, %{tests: tests, sources: sources}} end)
      %Index{seen: %{@test_file => %{covered: @covered, whole: %{rules => marks}}}}
    end

    defp facts(now, base, more) do
      Map.merge(
        %{
          now: fn @test_file -> now end,
          base: fn @test_file -> base end,
          rules: "rules",
          rules_changed?: false,
          gone?: &(&1 == "lib/gone.ex")
        },
        more
      )
    end

    defp how(index, now, base, renamed \\ %{}, more \\ %{}) do
      known = Tested.knowledge([@test_file], index, renamed, facts(now, base, more))[@test_file]
      # No file is gone in most cases.
      if known[:gone] == [], do: Map.delete(known, :gone), else: known
    end

    test "a test is known when a whole run probed the content at the base" do
      for whole <- [%{"old" => :every_test}, %{"old" => :every_test, "new" => :every_test}] do
        assert how(seen(whole), "new", "old") == %{how: :known, covered: @covered}
      end

      # Only its mode changed, say.
      assert how(seen(%{"old" => :every_test}), "old", "old").how == :known
    end

    test "with some tests of it excluded, it says so" do
      whole = %{"old" => :some_tests, "new" => :every_test}
      assert how(seen(whole), "new", "old") == %{how: :excluded, covered: @covered}
    end

    test "it is not known when one probed only the current content, or none" do
      assert how(seen(%{"new" => :every_test}), "new", "old") ==
               %{how: :unknown, covered: @covered}

      assert how(seen(%{"new" => :some_tests}), "new", nil).how == :unknown
    end

    test "another content than the current one and the base's is an older one" do
      assert how(seen(%{"mid" => :every_test}), "new", "old") ==
               %{how: :older, covered: @covered}

      assert how(seen(%{"mid" => :some_tests, "new" => :every_test}), "new", nil).how == :older
    end

    test "a test no whole run probed is unknown, and its base is not read" do
      unread = %{base: fn _test -> flunk("read the base") end}
      knowledge = &%{@test_file => how(&1, "new", nil, %{}, unread)}

      for index <- [nil, %Index{}],
          do: assert(knowledge.(index) == %{@test_file => %{how: :unknown, covered: %{}}})

      # An index 0.5.2 wrote: its records are what it has seen, none of it whole.
      record = %{hash: "old", hit_functions: @covered}

      for index <- [seen(%{}), %Index{files: %{@test_file => record}}],
          do: assert(knowledge.(index) == %{@test_file => %{how: :unknown, covered: @covered}})
    end

    # HOL-299 review H1: a rename's old path, a deleted test, is followed by what it covered.
    test "a renamed test is known when the index has seen its old path" do
      old = %Index{seen: %{"test/old_test.exs" => %{covered: @covered, whole: %{}}}}
      renamed = %{@test_file => "test/old_test.exs"}
      assert how(old, "new", nil, renamed) == %{how: :known, covered: %{}}

      both = put_in(old.seen[@test_file], seen(%{"new" => :every_test}).seen[@test_file])
      assert how(both, "new", nil, renamed) == %{how: :known, covered: @covered}

      assert how(old, "new", nil, %{@test_file => "test/other_test.exs"}).how == :unknown
    end

    # Review 0.6.0-461 B1.
    test "a content probed under other rules is not known, whatever its tests" do
      for tests <- [:every_test, :some_tests] do
        index = seen(%{"old" => tests}, [], "other rules")
        assert how(index, "new", "old") == %{how: :unknown, covered: @covered, new_rules: true}

        # Not said of a test the rules now know, if only by a content that is not the base's.
        marks = index.seen[@test_file].whole["other rules"]
        both = &put_in(seen(&1).seen[@test_file].whole["other rules"], marks)
        refute Map.has_key?(how(both.(%{"mid" => :every_test}), "new", "old"), :new_rules)
        assert how(both.(%{"new" => :every_test}), "new", "old").new_rules

        # This branch changed them, so no index its base can have knows them.
        changed = &how(&1, "new", &2, %{}, %{rules_changed?: true}).how
        assert changed.(index, "old") == :older
        assert changed.(index, "older") == :unknown

        assert changed.(seen(%{"old" => tests}, ["lib/gone.ex"], "other rules"), "old") ==
                 :unknown

        assert changed.(seen(%{"old" => :every_test}), "old") == :known
        assert changed.(nil, "old") == :unknown
      end
    end

    # Review 0.6.0-461 B1.
    test "a content whose test ran a source file that is gone is not known, and names it" do
      ran = ["lib/a.ex", "lib/gone.ex"]

      for tests <- [:every_test, :some_tests] do
        assert how(seen(%{"old" => tests}, ran), "new", "old") ==
                 %{how: :unknown, covered: @covered, gone: ["lib/gone.ex"]}
      end

      assert how(seen(%{"old" => :every_test}, ["lib/a.ex"]), "new", "old").how == :known

      # Another content may still count: the one the base has, or an older one.
      marks = fn whole ->
        marks = Map.new(whole, fn {hash, ran} -> {hash, %{tests: :every_test, sources: ran}} end)
        put_in(seen(%{}).seen[@test_file].whole["rules"], marks)
      end

      assert how(marks.(%{"old" => [], "mid" => ran}), "new", "old") ==
               %{how: :known, covered: @covered}

      assert how(marks.(%{"old" => ran, "mid" => [], "new" => ran}), "new", "old") ==
               %{how: :older, covered: @covered, gone: ["lib/gone.ex"]}
    end
  end

  # HOL-299: a changed test the index does not know is followed by name, or by nothing, and
  # the run says which.
  describe "followed_by_name/5" do
    test "a test the index does not know is followed by its conventional sources kept",
         %{tmp_dir: dir} do
      keep? = &(&1 in ["lib/a/b.ex", "src/a/b.ex"])
      config = config(dir, ["lib", "src", "other"])
      tests = ["test/a/b_test.exs"]

      assert Tested.followed_by_name(tests, config, ["test"], unknown(tests), keep?) ==
               [%{test: "test/a/b_test.exs", sources: ["lib/a/b.ex", "src/a/b.ex"]}]
    end

    test "with no conventional source kept, a test is listed with none", %{tmp_dir: dir} do
      config = config(dir, ["lib"])
      unknown = unknown(["test/x_test.exs", "other/x_test.exs"])

      assert Tested.followed_by_name(["test/x_test.exs"], config, ["test"], unknown, &(&1 == "")) ==
               [%{test: "test/x_test.exs", sources: []}]

      assert Tested.followed_by_name(["other/x_test.exs"], config, ["test"], unknown, &keep_all/1) ==
               [%{test: "other/x_test.exs", sources: []}]
    end

    test "the tests the index knows are left out, the others in the order given",
         %{tmp_dir: dir} do
      knowledge = %{
        "test/a_test.exs" => %{how: :known, covered: %{"lib/a.ex" => :all}},
        "test/b_test.exs" => %{how: :unknown, covered: %{}},
        "test/c_test.exs" => %{how: :older, covered: %{"lib/a.ex" => :all}},
        "test/d_test.exs" => %{how: :excluded, covered: %{}},
        "test/e_test.exs" => %{how: :unknown, covered: %{}, gone: ["lib/gone.ex"]},
        "test/f_test.exs" => %{how: :older, covered: %{}, gone: []},
        "test/g_test.exs" => %{how: :unknown, covered: %{}, gone: [], new_rules: true}
      }

      tests = for name <- ~w(c a d b e f g), do: "test/#{name}_test.exs"

      assert Tested.followed_by_name(
               tests,
               config(dir, ["lib"]),
               ["test"],
               knowledge,
               &keep_all/1
             ) ==
               [
                 %{test: "test/c_test.exs", sources: ["lib/c.ex"]},
                 %{test: "test/d_test.exs", sources: ["lib/d.ex"], excluded: true},
                 %{test: "test/b_test.exs", sources: ["lib/b.ex"]},
                 %{test: "test/e_test.exs", sources: ["lib/e.ex"], gone: ["lib/gone.ex"]},
                 %{test: "test/f_test.exs", sources: ["lib/f.ex"]},
                 %{test: "test/g_test.exs", sources: ["lib/g.ex"], new_rules: true}
               ]
    end
  end
end
