defmodule Juggernaut.TestTagsTest do
  # The test categories hold: every test module is a unit or an integration module, a tag
  # outside the registry fails the run, and a unit test that reaches for an integration
  # resource fails before it builds anything.
  use Juggernaut.UnitCase, async: true

  import ExUnit.CaptureIO

  alias Juggernaut.FixtureProject
  alias Juggernaut.MisclassifiedError
  alias Juggernaut.TestCategory
  alias Juggernaut.TestPaths
  alias Juggernaut.TestTags

  @repo Path.expand("../..", __DIR__)

  defp module(tests), do: %ExUnit.TestModule{name: Demo, file: "demo_test.exs", tests: tests}

  defp test_with(tags) do
    %ExUnit.Test{
      name: :"test t",
      module: Demo,
      tags: Map.merge(%{file: "demo_test.exs", line: 3, test_type: :test, registered: %{}}, tags)
    }
  end

  describe "check/2" do
    test "registered tags pass in either category, and so do ExUnit's own keys" do
      tags = %{harness: true, timeout: 5, capture_log: true, tmp: true, describe: "d"}
      assert TestTags.check(:unit, module([test_with(tags)])) == :ok

      integration = %{fixture: true, e2e: true, db: true, describe_line: 2}
      assert TestTags.check(:integration, module([test_with(integration)])) == :ok
    end

    test "a tag outside the registry is refused, named with its test" do
      assert {:error, [message]} = TestTags.check(:unit, module([test_with(%{slow: true})]))
      assert message =~ ":slow"
      assert message =~ "test t"
      assert message =~ "demo_test.exs:3"
    end

    test "ExUnit's :tmp_dir is refused: its directory is made under the checkout" do
      assert {:error, [message]} = TestTags.check(:unit, module([test_with(%{tmp_dir: true})]))
      assert message =~ ":tmp_dir"
      assert message =~ ":tmp"
    end

    test "a unit module may not carry an integration tag" do
      for tag <- [:fixture, :e2e, :db] do
        assert {:error, [message]} = TestTags.check(:unit, module([test_with(%{tag => true})]))
        assert message =~ inspect(tag)
        assert message =~ "Juggernaut.IntegrationCase"
      end
    end

    test "an :e2e or :db module is an integration module, which always carries :fixture" do
      assert {:error, [message]} =
               TestTags.check(:integration, module([test_with(%{e2e: true})]))

      assert message =~ ":fixture"
    end

    test "every problem of every test is reported, in test order" do
      tests = [test_with(%{slow: true}), %{test_with(%{fixture: true}) | name: :"test u"}]
      assert {:error, [first, second]} = TestTags.check(:unit, module(tests))
      assert first =~ ":slow"
      assert second =~ "test u"
    end
  end

  describe "check_filters!/1" do
    test "registered tags and ExUnit's filters pass" do
      config = [include: [:fixture, {:db, "true"}], exclude: [:test, :e2e, location: {"a", 1}]]
      assert TestTags.check_filters!(config) == :ok
    end

    test "a filter on a tag no test can carry fails the run" do
      error = assert_raise ArgumentError, fn -> TestTags.check_filters!(exclude: [:fixtures]) end
      assert error.message =~ ":fixtures"
    end
  end

  describe "the templates check at compile time" do
    test "a unit module with an unregistered tag does not compile" do
      source = """
      defmodule Juggernaut.TestTagsTest.Bogus do
        use Juggernaut.UnitCase, register: false
        @tag :bogus
        test "x", do: assert(true)
      end
      """

      error =
        assert_raise ArgumentError, fn ->
          capture_io(:stderr, fn -> Code.compile_string(source) end)
        end

      assert error.message =~ ":bogus"
    end

    test "a test put in the unit category on purpose, though tagged :fixture, does not compile" do
      source = """
      defmodule Juggernaut.TestTagsTest.Misplaced do
        use Juggernaut.UnitCase, register: false
        @moduletag :fixture
        test "x", do: assert(true)
      end
      """

      error =
        assert_raise ArgumentError, fn ->
          capture_io(:stderr, fn -> Code.compile_string(source) end)
        end

      assert error.message =~ "Juggernaut.IntegrationCase"
    end
  end

  describe "a unit test that builds a fixture project" do
    test "fails, before anything is copied" do
      name = "misclassified_#{System.unique_integer([:positive])}"

      error =
        assert_raise MisclassifiedError, fn -> FixtureProject.copy!("plain_lib", name) end

      assert error.message =~ "FixtureProject.copy!"
      assert error.message =~ "Juggernaut.IntegrationCase"
      refute File.exists?(Path.join(Mix.Project.build_path(), "fixture_" <> name))
    end

    test "fails from a task it starts too" do
      task = Task.async(fn -> catch_error(TestCategory.integration!("a pool")) end)
      assert %MisclassifiedError{} = Task.await(task)
    end

    test "is allowed in an integration test's process" do
      task =
        Task.async(fn ->
          TestCategory.enter(:integration)
          TestCategory.integration!("a pool")
        end)

      assert Task.await(task) == :ok
    end
  end

  describe ":tmp" do
    @describetag :tmp

    test "gives a fresh directory under the system temp directory, not the checkout",
         %{tmp_dir: dir} do
      assert File.dir?(dir)
      assert File.ls!(dir) == []
      assert String.starts_with?(dir, System.tmp_dir!())
      refute String.starts_with?(dir, @repo)
      assert dir =~ TestPaths.tmp_dir_tag()
    end

    test "is outside any git repository, so git there never reads this one", %{tmp_dir: dir} do
      {out, status} =
        System.cmd("git", ["rev-parse", "--git-dir"], cd: dir, stderr_to_stdout: true)

      assert status != 0
      assert out =~ "not a git repository"
    end
  end

  test "a context without :tmp gets no directory" do
    assert TestPaths.tmp_context(%{module: Demo, test: :"test t"}) == %{}
  end

  test "git under the build path never reads this checkout's repository" do
    dir = Path.join(Mix.Project.build_path(), "jg_ceiling_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    {out, status} = System.cmd("git", ["rev-parse", "--git-dir"], cd: dir, stderr_to_stdout: true)
    assert status != 0
    assert out =~ "not a git repository"
  end

  test "every test module is a unit or an integration module" do
    files =
      Path.wildcard(Path.join(@repo, "test/**/*_test.exs"))
      |> Enum.reject(&String.contains?(&1, "/test/fixtures/"))

    assert length(files) > 100

    for file <- files do
      text = File.read!(file)

      assert text =~ ~r/^  use Juggernaut\.(Unit|Integration)Case\b/m,
             "#{Path.relative_to(file, @repo)} uses neither Juggernaut.UnitCase nor Juggernaut.IntegrationCase"

      refute text =~ ~r/^  use ExUnit\.Case\b/m,
             "#{Path.relative_to(file, @repo)} uses ExUnit.Case directly"
    end
  end
end
