defmodule Juggernaut.Pool.EnvTest do
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Config
  alias Juggernaut.Pool.Env

  defp config(opts) do
    defaults = [
      workers: :auto,
      worker_schedulers: 2,
      connections: [budget: :none, per_worker: :auto]
    ]

    struct(Config, Keyword.merge(defaults, opts))
  end

  describe "render/3" do
    test "fills the controller's values and the worker index" do
      templates = [
        {"MIX_TEST_PARTITION", "${MIX_TEST_PARTITION}_jg{worker}"},
        {"DB", "db_${USER}_${MISSING}{worker}"},
        {"PLAIN", "as written"}
      ]

      env = %{"MIX_TEST_PARTITION" => "_notbot", "USER" => "me"}

      assert Env.render(templates, 3, env) == [
               {"MIX_TEST_PARTITION", "_notbot_jg3"},
               {"DB", "db_me_3"},
               {"PLAIN", "as written"}
             ]

      assert Env.render(templates, :boot, %{}) == [
               {"MIX_TEST_PARTITION", "_jgboot"},
               {"DB", "db__boot"},
               {"PLAIN", "as written"}
             ]
    end

    test "each boot-lane slot gets a partition of its own" do
      templates = [{"MIX_TEST_PARTITION", "${MIX_TEST_PARTITION}_jg{worker}"}]
      env = %{"MIX_TEST_PARTITION" => "_notbot"}

      assert Env.render(templates, {:boot, 1}, env) == [{"MIX_TEST_PARTITION", "_notbot_jgboot1"}]
      assert Env.render(templates, {:boot, 2}, env) == [{"MIX_TEST_PARTITION", "_notbot_jgboot2"}]
    end

    test "leaves text that only looks like a reference alone" do
      assert Env.render([{"A", "$HOME ${1BAD} {other}"}], 1, %{"HOME" => "/h"}) ==
               [{"A", "$HOME ${1BAD} {other}"}]
    end
  end

  test "os_env/3 sets Mix's test env and deps mirror, unsets build paths, then the rendered pairs" do
    env = Env.os_env("/sb_deps", [{"MIX_TEST_PARTITION", "_jg1"}], [{"EXTRA", "x"}])

    assert {~c"MIX_ENV", ~c"test"} in env
    assert {~c"MIX_DEPS_PATH", ~c"/sb_deps"} in env
    assert {~c"MIX_BUILD_PATH", false} in env
    assert {~c"MIX_EXS", false} in env
    assert List.last(env) == {~c"EXTRA", ~c"x"}
    assert Enum.find_index(env, &(elem(&1, 0) == ~c"MIX_TEST_PARTITION")) > 4
  end

  test "args/3 caps schedulers and adds each code path" do
    assert Env.args(2, ["/a/ebin", "/b/ebin"]) ==
             [~c"+S", ~c"2", ~c"-pa", ~c"/a/ebin", ~c"-pa", ~c"/b/ebin"]
  end

  test "args/3 creates the boot's schedulers with the worker's online, when more" do
    assert Env.args(2, ["/a/ebin"], 16) == [~c"+S", ~c"16:2", ~c"-pa", ~c"/a/ebin"]
    assert Env.args(4, [], 4) == [~c"+S", ~c"4"]
    assert Env.args(4, [], 2) == [~c"+S", ~c"4"]
    assert Env.args(2, [], nil) == [~c"+S", ~c"2"]
  end

  test "code_paths/0 are Elixir's own applications and Juggernaut's ebin, all on disk" do
    paths = Env.code_paths()
    assert List.last(paths) == Application.app_dir(:juggernaut, "ebin")
    assert Application.app_dir(:ex_unit, "ebin") in paths
    assert Application.app_dir(:mix, "ebin") in paths
    assert Enum.all?(paths, &File.dir?/1)
  end

  describe "size/2" do
    test "without a budget the pool is Config.workers/2" do
      assert Env.size(config(workers: 6), 20) == {:ok, 6}
      assert Env.size(config([]), 20) == {:ok, 8}
      assert Env.size(config([]), 3) == {:ok, 1}
    end

    test "a budget cuts the pool to the workers whose connections fit" do
      # :auto per worker is twice worker_schedulers: 4.
      assert Env.size(config(workers: 8, connections: [budget: 36, per_worker: :auto]), 20) ==
               {:ok, 8}

      assert Env.size(config(workers: 8, connections: [budget: 18, per_worker: :auto]), 20) ==
               {:ok, 4}

      assert Env.size(config(workers: 3, connections: [budget: 10, per_worker: 10]), 20) ==
               {:ok, 1}
    end

    test "a reserve keeps peers' room out of a budget that binds, while one worker fits" do
      budget = fn n -> config(workers: 8, connections: [budget: n, per_worker: 4]) end

      # 32 fits 8: one kept for the server's boot worker leaves 7.
      assert Env.size(budget.(32), 20, 1) == {:ok, 7}
      # 40 fits 10, more than the 8 wanted: the reserve costs nothing.
      assert Env.size(budget.(40), 20, 1) == {:ok, 8}
      # 4 fits only 1, which the pool keeps.
      assert Env.size(budget.(4), 20, 1) == {:ok, 1}
      # No budget: nothing to keep room in.
      assert Env.size(config(workers: 8), 20, 1) == {:ok, 8}
    end

    test "a budget below one worker is a config error" do
      assert {:error, %Juggernaut.Error{type: :config, message: message, details: details}} =
               Env.size(config(connections: [budget: 3, per_worker: :auto]), 20)

      assert message =~ "connection budget (3) is below one worker's connections (4)"
      assert details == %{budget: 3, per_worker: 4}
    end

    test "per_worker/1 is twice the schedulers unless given" do
      assert Env.per_worker(config(worker_schedulers: 3)) == 6
      assert Env.per_worker(config(connections: [budget: :none, per_worker: 7])) == 7
    end
  end
end
