defmodule Juggernaut.ConfigTest do
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Config
  alias Juggernaut.Error

  @moduletag :tmp

  test "test_paths/1: :project is the project's (test by default), a list is itself" do
    assert Config.test_paths(struct(Config, test_paths: :project)) == ["test"]
    assert Config.test_paths(struct(Config, test_paths: ["spec", "t"])) == ["spec", "t"]
  end

  defp project(dir, config \\ nil, lock \\ "%{}\n") do
    File.mkdir_p!(Path.join(dir, "lib"))
    File.write!(Path.join(dir, "mix.lock"), lock)
    if config, do: File.write!(Path.join(dir, ".juggernaut.exs"), config)
    dir
  end

  defp load(dir, env \\ %{}), do: Config.load(dir, env)

  defp error_message(dir, config) do
    assert {:error, %Error{type: :config} = error} = load(project(dir, config))
    error.message
  end

  describe "load/2 defaults" do
    test "no .juggernaut.exs gives every default", %{tmp_dir: dir} do
      assert {:ok, %Config{} = config} = load(project(dir))
      assert config.file == nil
      assert config.root == dir
      assert config.paths == ["lib"]
      assert config.exclude == []
      assert config.test_paths == :project
      assert config.core == []
      assert config.unmatched_core == :error
      assert config.thresholds == [core: 100, changed: 80, per: :file]
      assert config.no_coverage == :count
      assert config.timeouts == :killed
      assert config.unproven == :fail
      assert config.base == "main"
      assert config.workers == :auto
      assert config.worker_schedulers == 2
      assert config.operators == :default
      assert config.ignore_prefixes == ["juggernaut:ignore", "mutare:ignore"]
      assert config.strict_ignores == false
      assert config.deprecated_prefixes == ["mutare:ignore"]
      assert config.require_index == false
      assert config.raw_calls == []
      assert config.skip_calls == []
      assert config.arid_calls == []
      assert config.bisect == 32
      assert config.timeout == [multiplier: 3.0, min_ms: 1_000]

      assert config.test_lanes == [
               integration: [tags: [:integration], paths: ["test/integration/**"], timeout: []]
             ]

      assert config.env == [{"MIX_TEST_PARTITION", "${MIX_TEST_PARTITION}_jg{worker}"}]
      assert config.worker_setup == :test_alias
      assert config.lasting_supervisors == []
      assert config.connections == [budget: :none, per_worker: :auto]
      assert config.cache == true
      assert config.refuse_env == :secrets
      assert config.cache_env == []
      assert config.fingerprint =~ ~r/\A[0-9a-f]{64}\z/
    end

    test "nested groups keep their defaults for keys not given", %{tmp_dir: dir} do
      assert {:ok, config} =
               load(
                 project(
                   dir,
                   "[thresholds: [changed: 70], timeout: [min_ms: 50], connections: [budget: 40]]"
                 )
               )

      assert config.thresholds == [core: 100, changed: 70, per: :file]
      assert config.timeout == [multiplier: 3.0, min_ms: 50]
      assert config.connections == [budget: 40, per_worker: :auto]
      assert config.file == Path.join(dir, ".juggernaut.exs")
    end

    test "notbot's configuration loads", %{tmp_dir: dir} do
      File.mkdir_p!(Path.join(dir, "credo"))
      File.mkdir_p!(Path.join(dir, "gates"))

      config = """
      [
        paths: ["lib", "credo", "gates"],
        core: ["lib/notbot/approvals/grant.ex", Notbot.Core, "Notbot.Policy.*"],
        thresholds: [core: 100, changed: 80, per: :file],
        no_coverage: :fail,
        timeouts: :survived,
        raw_calls: [{Ecto.Query, :from}, {Ecto.Schema, :schema}, {Ecto.Schema, :embedded_schema}]
      ]
      """

      assert {:ok, loaded} = load(project(dir, config))
      assert loaded.no_coverage == :fail

      assert loaded.raw_calls == [
               {Ecto.Query, :from},
               {Ecto.Schema, :schema},
               {Ecto.Schema, :embedded_schema}
             ]
    end

    test "JUGGERNAUT_BASE overrides base", %{tmp_dir: dir} do
      assert {:ok, config} =
               load(project(dir, ~s([base: "develop"])), %{"JUGGERNAUT_BASE" => "origin/main"})

      assert config.base == "origin/main"
      assert {:ok, config} = load(dir, %{"JUGGERNAUT_BASE" => ""})
      assert config.base == "develop"
    end
  end

  describe "load/2 errors (exit 2, file named)" do
    test "a file that is not a keyword list", %{tmp_dir: dir} do
      assert error_message(dir, ~s(%{workers: 2})) ==
               ".juggernaut.exs: must evaluate to a keyword list, got: %{workers: 2}"

      assert error_message(dir, ~s(["lib"])) ==
               ~s(.juggernaut.exs: must evaluate to a keyword list, got: ["lib"])
    end

    test "a key given twice, at the top or in a nested group", %{tmp_dir: dir} do
      assert error_message(dir, "[workers: 1, workers: 2]") ==
               ".juggernaut.exs: key :workers given twice"

      assert error_message(dir, "[thresholds: [core: 90, core: 100]]") ==
               ".juggernaut.exs: key :core given twice (in options [:thresholds])"

      assert error_message(dir, "[test_lanes: [integration: [tags: [], tags: [:db]]]]") ==
               ".juggernaut.exs: key :tags given twice (in options [:test_lanes, :integration])"

      assert error_message(dir, "[test_lanes: [integration: [timeout: [min_ms: 1, min_ms: 2]]]]") ==
               ".juggernaut.exs: key :min_ms given twice (in options [:test_lanes, :integration, :timeout])"
    end

    test "unknown keys are reported together", %{tmp_dir: dir} do
      message = error_message(dir, "[wokers: 2, foo: 1]")
      assert message =~ ".juggernaut.exs: unknown options [:wokers, :foo]"
      assert message =~ "valid options are:"
    end

    test "lasting_supervisors takes registered supervisor names", %{tmp_dir: dir} do
      assert {:ok, config} =
               load(project(dir, "[lasting_supervisors: [Req.FinchSupervisor, :my_sessions]]"))

      assert config.lasting_supervisors == [Req.FinchSupervisor, :my_sessions]

      assert error_message(dir, ~s([lasting_supervisors: ["Req.FinchSupervisor"]])) =~
               "invalid list in :lasting_supervisors option"
    end

    test "lasting_servers takes server modules, none by default", %{tmp_dir: dir} do
      assert {:ok, config} = load(project(dir, "[]"))
      assert config.lasting_servers == []

      assert {:ok, config} = load(project(dir, "[lasting_servers: [MyApp.Debug.Buffer]]"))
      assert config.lasting_servers == [MyApp.Debug.Buffer]

      assert error_message(dir, ~s([lasting_servers: ["MyApp.Debug.Buffer"]])) =~
               "invalid list in :lasting_servers option"
    end

    test "a nested value error carries its path", %{tmp_dir: dir} do
      assert error_message(dir, "[thresholds: [core: 200]]") ==
               ".juggernaut.exs: invalid value for :core option: expected one of 0..100, got: 200 (in options [:thresholds])"
    end

    test "a syntax error or a raise while evaluating", %{tmp_dir: dir} do
      assert error_message(dir, "[workers: ") =~ ".juggernaut.exs: could not evaluate:"
      File.write!(Path.join(dir, ".juggernaut.exs"), ~s(raise "boom"))
      assert {:error, %Error{type: :config, message: message}} = load(dir)
      assert message =~ ".juggernaut.exs: could not evaluate:"
      assert message =~ "boom"
    end

    test "a throw or an exit while evaluating", %{tmp_dir: dir} do
      assert error_message(dir, "throw(:oops)") ==
               ".juggernaut.exs: could not evaluate: throw :oops"

      assert error_message(dir, "exit(:boom)") ==
               ".juggernaut.exs: could not evaluate: exit :boom"
    end

    test "a path that does not exist", %{tmp_dir: dir} do
      assert error_message(dir, ~s([paths: ["lib", "src"]])) ==
               ~s(.juggernaut.exs: :paths entry "src" does not exist)
    end

    test "an empty paths list", %{tmp_dir: dir} do
      assert error_message(dir, "[paths: []]") =~ "expected a non-empty list of strings"
    end

    test "an unknown operator lists the valid names", %{tmp_dir: dir} do
      message = error_message(dir, "[operators: [:relational, :nope]]")
      assert message =~ "unknown operator :nope"
      assert message =~ "relational"
      assert message =~ "literal"
    end

    test "an empty operators list is refused rather than scoring nothing", %{tmp_dir: dir} do
      message = error_message(dir, "[operators: []]")
      assert message =~ "invalid value for :operators option"
      assert message =~ "an empty list selects no operators"
    end

    test "operators accept families, categories, :default and :all", %{tmp_dir: dir} do
      assert {:ok, %{operators: [:relational, :literal]}} =
               load(project(dir, "[operators: [:relational, :literal]]"))

      assert {:ok, %{operators: :all}} = load(project(dir, "[operators: :all]"))
    end

    test "call routes must have a known shape", %{tmp_dir: dir} do
      assert {:ok, %{raw_calls: [{Ecto.Query, :from, 2, [0]}, {:*, :inspect}]}} =
               load(project(dir, "[raw_calls: [{Ecto.Query, :from, 2, [0]}, {:*, :inspect}]]"))

      assert error_message(dir, ~s([raw_calls: [{Ecto.Query, "from"}]])) =~
               ~s(invalid call {Ecto.Query, "from"})

      assert error_message(dir, "[skip_calls: [{Mixpanel, :track, 3, [0]}]]") =~
               "invalid call {Mixpanel, :track, 3, [0]}"

      assert error_message(dir, "[arid_calls: [{Logger, :info, -1}]]") =~ "invalid call"
    end

    test "timeout multiplier must exceed 1.0", %{tmp_dir: dir} do
      assert error_message(dir, "[timeout: [multiplier: 1.0]]") =~
               "expected a number greater than 1.0, got: 1.0"

      assert {:ok, %{timeout: [multiplier: 2, min_ms: 1_000]}} =
               load(project(dir, "[timeout: [multiplier: 2]]"))
    end

    test "test_lanes take tags, path globs and a timeout of their own", %{tmp_dir: dir} do
      assert {:ok, config} =
               load(
                 project(dir, "[test_lanes: [integration: [tags: [:db], timeout: [min_ms: 9]]]]")
               )

      assert config.test_lanes == [
               integration: [tags: [:db], paths: ["test/integration/**"], timeout: [min_ms: 9]]
             ]

      assert error_message(dir, "[test_lanes: [integration: [tags: [\"db\"]]]]") =~
               "expected atom, got: \"db\" (in options [:test_lanes, :integration])"

      assert error_message(dir, "[test_lanes: [integration: [timeout: [multiplier: 1]]]]") =~
               "expected a number greater than 1.0, got: 1"

      assert error_message(dir, "[test_lanes: [unit: []]]") =~ "unknown options [:unit]"
    end

    test "env entries are {name, template} strings", %{tmp_dir: dir} do
      assert error_message(dir, ~s([env: [{:PARTITION, "x"}]])) =~
               "expected {name, template} strings"
    end

    test "cache_env names environment variables", %{tmp_dir: dir} do
      assert {:ok, %{cache_env: ["FLAG"]}} = load(project(dir, ~s([cache_env: ["FLAG"]])))
      assert error_message(dir, ~s([cache_env: [:FLAG]])) =~ "cache_env"
      assert error_message(dir, ~s([cache_env: [""]])) =~ "cache_env"
      assert error_message(dir, ~s([cache_env: ["A=B"]])) =~ "cache_env"

      assert error_message(dir, ~s([cache_env: [:FLAG]])) =~
               "expected a list of environment variable names, got: [:FLAG]"

      assert error_message(dir, ~s([cache_env: "FLAG"])) =~
               "expected a list of environment variable names, got: \"FLAG\""
    end

    test "refuse_env regexes must compile", %{tmp_dir: dir} do
      assert error_message(dir, ~s([refuse_env: ["(unclosed"]])) =~ "invalid regex \"(unclosed\""
      assert {:ok, %{refuse_env: []}} = load(project(dir, "[refuse_env: []]"))
    end

    test "ignore prefixes must be non-empty strings", %{tmp_dir: dir} do
      assert error_message(dir, ~s([ignore_prefixes: [""]])) =~
               "expected a non-empty list of strings"
    end
  end

  test "keys/0 lists the options, each a field of the config", %{tmp_dir: dir} do
    {:ok, config} = load(project(dir, "[]"))
    assert :paths in Config.keys() and :require_index in Config.keys()
    assert Enum.reject(Config.keys(), &Map.has_key?(config, &1)) == []
  end

  describe "fingerprint" do
    test "unchanged by formatting or key order, changed by values", %{tmp_dir: dir} do
      {:ok, a} = load(project(dir, "[workers: 2, cache: false]"))
      {:ok, b} = load(project(dir, "[\n  cache: false,\n  workers: 2\n]\n"))
      {:ok, c} = load(project(dir, "[workers: 3, cache: false]"))
      assert a.fingerprint == b.fingerprint
      refute a.fingerprint == c.fingerprint
    end

    test "a nested key order does not matter, a nested value does", %{tmp_dir: dir} do
      {:ok, a} = load(project(dir, "[thresholds: [core: 100, changed: 70]]"))
      {:ok, b} = load(project(dir, "[thresholds: [changed: 70, core: 100]]"))
      {:ok, c} = load(project(dir, "[thresholds: [changed: 71, core: 100]]"))
      assert a.fingerprint == b.fingerprint
      refute a.fingerprint == c.fingerprint
    end

    test "reads a nested group whatever its key order, and a list of mixed routes as it is" do
      print = &Config.fingerprint(&1, "lock", "code")
      groups = [thresholds: [core: 100, changed: 70], timeout: [min_ms: 50, multiplier: 2.0]]
      turned = for {key, group} <- Enum.reverse(groups), do: {key, Enum.reverse(group)}
      assert print.(groups) == print.(turned)

      # Routes with and without an arity make no keyword list.
      mixed = [raw_calls: [{Query, :where}, {Query, :select, 2}]]
      assert print.(mixed) == print.(mixed)
      refute print.(mixed) == print.(raw_calls: [{Query, :where}, {Query, :select, 3}])
    end

    # HOL-473: a kill a build cached (0.5.2's, or an earlier 0.6.0 build's, scored on a
    # cold worker) is never replayed by a build whose code differs: the cache's globals
    # rest on this fingerprint (`Juggernaut.Cache.globals/4`), which drops it whole.
    test "changes with Juggernaut's code, and is this build's by default" do
      opts = [workers: 2]

      assert Config.fingerprint(opts, "lock") ==
               Config.fingerprint(opts, "lock", Juggernaut.code_id())

      refute Config.fingerprint(opts, "lock", "0.5.2 code") ==
               Config.fingerprint(opts, "lock", "0.6.0 code")
    end

    test "changes with mix.lock, and not with the environment base override", %{tmp_dir: dir} do
      {:ok, a} = load(project(dir, "[]", "%{a: 1}\n"))
      {:ok, b} = load(project(dir, "[]", "%{a: 2}\n"))
      refute a.fingerprint == b.fingerprint
      {:ok, c} = load(dir, %{"JUGGERNAUT_BASE" => "other"})
      assert b.fingerprint == c.fingerprint
    end

    test "is not changed by plan_limit, which only decides whether a run starts",
         %{tmp_dir: dir} do
      {:ok, a} = load(project(dir, "[]"))
      {:ok, b} = load(project(dir, "[plan_limit: 10]"))
      {:ok, c} = load(project(dir, "[plan_limit: :none]"))
      assert a.plan_limit == 5_000 and b.plan_limit == 10 and c.plan_limit == :none
      assert a.fingerprint == b.fingerprint and b.fingerprint == c.fingerprint
      assert error_message(dir, "[plan_limit: 0]") =~ "plan_limit"
    end

    test "is not changed by unmatched_core, which only decides whether a run starts",
         %{tmp_dir: dir} do
      {:ok, a} = load(project(dir, "[]"))
      {:ok, b} = load(project(dir, "[unmatched_core: :warn]"))
      assert a.unmatched_core == :error and b.unmatched_core == :warn
      assert a.fingerprint == b.fingerprint
      assert error_message(dir, "[unmatched_core: :ignore]") =~ "unmatched_core"
    end

    test "is not changed by require_index, which only decides whether a run starts",
         %{tmp_dir: dir} do
      {:ok, a} = load(project(dir, "[]"))
      {:ok, b} = load(project(dir, "[require_index: true]"))
      assert a.require_index == false and b.require_index == true
      assert a.fingerprint == b.fingerprint
      assert error_message(dir, "[require_index: :yes]") =~ "require_index"
    end

    # Review 0.6.0-461 B1: what the coverage index knows of a test holds under these.
    test "mutant_rules/1 changes with each key that decides a whole run's mutants, and no other",
         %{tmp_dir: dir} do
      rules = fn options ->
        {:ok, config} = load(project(dir, options))
        Config.mutant_rules(config)
      end

      File.mkdir_p!(Path.join(dir, "src"))
      default = rules.("[]")

      changed =
        for options <- [
              ~s|[paths: ["lib", "src"]]|,
              ~s|[exclude: ["lib/a.ex"]]|,
              "[operators: [:relational]]",
              "[raw_calls: [{Ecto.Query, :from}]]",
              "[skip_calls: [{Ecto.Query, :from}]]",
              ~s|[ignore_prefixes: ["juggernaut:ignore"]]|
            ],
            do: rules.(options)

      assert length(Enum.uniq([default | changed])) == 7

      for options <- [
            ~s|[paths: ["lib/"], operators: :all]|,
            ~s|[core: ["lib/**"], unmatched_core: :warn, arid_calls: [{IO, :puts}]]|,
            "[bisect: 5, bisect_file: 9, require_index: true, timeouts: :survived]"
          ],
          do: assert(rules.(options) == default)

      order = &rules.("[paths: #{inspect(&1)}, exclude: #{inspect(&2)}]")
      assert order.(["lib", "src"], ["a", "b"]) == order.(["src", "lib/"], ["b", "a"])
    end

    test "is not changed by bisect, which only decides which mutants are proven",
         %{tmp_dir: dir} do
      {:ok, a} = load(project(dir, "[]"))
      {:ok, b} = load(project(dir, "[bisect: 64]"))
      assert a.bisect == 32 and b.bisect == 64
      assert a.fingerprint == b.fingerprint
      assert error_message(dir, "[bisect: 0]") =~ "bisect"
    end

    test "is not changed by bisect_file, the file's cap on those compiles (D-5)",
         %{tmp_dir: dir} do
      {:ok, a} = load(project(dir, "[]"))
      {:ok, b} = load(project(dir, "[bisect_file: 64]"))
      assert a.bisect_file == 128 and b.bisect_file == 64
      assert a.fingerprint == b.fingerprint
      assert error_message(dir, "[bisect_file: 0]") =~ "bisect_file"
    end

    test "is not changed by unproven, which only decides how a run is judged",
         %{tmp_dir: dir} do
      {:ok, a} = load(project(dir, "[]"))
      {:ok, b} = load(project(dir, "[unproven: :warn]"))
      assert a.unproven == :fail and b.unproven == :warn
      assert a.fingerprint == b.fingerprint
      assert error_message(dir, "[unproven: :ignore]") =~ "unproven"
    end

    test "a project without mix.lock still has a fingerprint", %{tmp_dir: dir} do
      File.mkdir_p!(Path.join(dir, "lib"))
      assert {:ok, config} = load(dir)
      assert config.fingerprint =~ ~r/\A[0-9a-f]{64}\z/
    end
  end

  describe "workers/2" do
    test ":auto is schedulers divided by worker_schedulers, between 1 and 8", %{tmp_dir: dir} do
      {:ok, config} = load(project(dir))
      assert Config.workers(config, 8) == 4
      assert Config.workers(config, 1) == 1
      assert Config.workers(config, 64) == 8
      assert Config.workers(%{config | workers: 5}, 64) == 5
    end
  end

  describe "refused_env/2" do
    test ":secrets names set, non-empty credential-like variables, sorted", %{tmp_dir: dir} do
      {:ok, config} = load(project(dir))

      env = %{
        "OPENAI_API_KEY" => "x",
        "GITHUB_TOKEN" => "y",
        "aws_region" => "z",
        "EMPTY_SECRET" => "",
        "HOME" => "/root"
      }

      assert Config.refused_env(config, env) == ["GITHUB_TOKEN", "OPENAI_API_KEY", "aws_region"]
    end

    test "a pattern list and an empty list", %{tmp_dir: dir} do
      {:ok, config} = load(project(dir, ~s([refuse_env: ["^MY_"]])))
      assert Config.refused_env(config, %{"MY_X" => "1", "API_KEY" => "2"}) == ["MY_X"]
      assert Config.refused_env(%{config | refuse_env: []}, %{"API_KEY" => "2"}) == []
    end

    test "check_env/2 is a config error naming only the variables", %{tmp_dir: dir} do
      {:ok, config} = load(project(dir))
      assert Config.check_env(config, %{"HOME" => "/root"}) == :ok

      assert {:error, %Error{type: :config} = error} =
               Config.check_env(config, %{"MY_TOKEN" => "s3cr3t"})

      assert error.message =~ "MY_TOKEN"
      refute error.message =~ "s3cr3t"
      assert error.details == %{env: ["MY_TOKEN"]}
    end
  end
end
