defmodule Juggernaut.TestLanesTest do
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Config
  alias Juggernaut.TestLanes

  @moduletag :tmp

  defp config(dir, opts) do
    File.mkdir_p!(Path.join(dir, "lib"))
    File.write!(Path.join(dir, ".juggernaut.exs"), inspect(opts))
    {:ok, config} = Config.load(dir, %{})
    config
  end

  @tests %{
    {A, :unit} => %{file: "test/a_test.exs", tags: []},
    {A, :tagged} => %{file: "test/a_test.exs", tags: [:integration]},
    {B, :in_dir} => %{file: "test/integration/b_test.exs", tags: []},
    {C, :db} => %{file: "test/c_test.exs", tags: [:db, :slow]},
    {D, :untagged} => %{file: "test/d_test.exs"}
  }

  test "by default the :integration tag and test/integration/ make a test integration",
       %{tmp_dir: dir} do
    assert TestLanes.integration(@tests, config(dir, [])) ==
             MapSet.new([{A, :tagged}, {B, :in_dir}])
  end

  test "the configured tags and path globs replace the defaults", %{tmp_dir: dir} do
    config = config(dir, test_lanes: [integration: [tags: [:db], paths: ["test/d_*"]]])
    assert TestLanes.integration(@tests, config) == MapSet.new([{C, :db}, {D, :untagged}])

    none = config(dir, test_lanes: [integration: [tags: [], paths: []]])
    assert TestLanes.integration(@tests, none) == MapSet.new()
  end

  test "integration?/2 needs one matching tag or path" do
    assert TestLanes.integration?(%{file: "x", tags: [:b]}, tags: [:a, :b])
    refute TestLanes.integration?(%{file: "x", tags: [:c]}, tags: [:a, :b])
    assert TestLanes.integration?(%{file: "test/e2e/x_test.exs"}, paths: ["test/e2e"])
    refute TestLanes.integration?(%{file: "test/x_test.exs"}, paths: ["test/e2e"])
    refute TestLanes.integration?(%{file: "test/x_test.exs", tags: [:a]}, [])
  end

  test "each lane's timeout: the integration lane's keys over the top-level ones",
       %{tmp_dir: dir} do
    plain = config(dir, timeout: [multiplier: 2.0, min_ms: 500])
    assert TestLanes.timeout(plain, :unit) == [multiplier: 2.0, min_ms: 500]
    assert Enum.sort(TestLanes.timeout(plain, :integration)) == [min_ms: 500, multiplier: 2.0]

    lanes =
      config(dir,
        timeout: [multiplier: 2.0, min_ms: 500],
        test_lanes: [integration: [timeout: [min_ms: 9_000]]]
      )

    assert TestLanes.timeout(lanes, :unit) == [multiplier: 2.0, min_ms: 500]
    assert Enum.sort(TestLanes.timeout(lanes, :integration)) == [min_ms: 9_000, multiplier: 2.0]
  end

  test "a config without test lanes (built in a test) has no integration test" do
    config = struct(Config, timeout: [multiplier: 3.0, min_ms: 1_000])
    assert TestLanes.integration(@tests, config) == MapSet.new()
    assert TestLanes.timeout(config, :integration) == [multiplier: 3.0, min_ms: 1_000]
  end
end
