defmodule Juggernaut.CLI.OptionsTest do
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.CLI.Options
  alias Juggernaut.Error

  @spec_ [
    options: [
      lane: [type: {:enum, [:inner, :gate, :release]}, default: :gate, doc: "Preset."],
      format: [type: {:enum, [:human, :agent]}, default: :human, env: "JUGGERNAUT_FORMAT"],
      files: [type: :string, keep: true, doc: "Files."],
      since: [type: :string],
      full: [type: :boolean],
      max_mutants: [type: :pos_integer],
      seed: [type: :non_neg_integer],
      budget: [type: :duration],
      run: [type: :run_ref, default: "latest"],
      cache: [type: :boolean, default: true]
    ],
    aliases: [f: :files],
    positional: {0, :infinity},
    exclusive: [[:files, :since, :full]]
  ]

  defp parse(argv, env \\ %{}), do: Options.parse(argv, @spec_, env)

  describe "parse/3" do
    test "fills defaults and returns positional arguments" do
      assert {:ok, opts, ["lib/a.ex"]} = parse(["lib/a.ex"])
      assert opts[:lane] == :gate
      assert opts[:format] == :human
      assert opts[:cache] == true
      assert opts[:run] == {:latest, 0}
      refute Keyword.has_key?(opts, :since)
    end

    test "casts enums, integers, durations and run references" do
      argv =
        ~w(--lane inner --max-mutants 5 --seed 0 --budget 5m --run latest~2 --no-cache)

      assert {:ok, opts, []} = parse(argv)
      assert opts[:lane] == :inner
      assert opts[:max_mutants] == 5
      assert opts[:seed] == 0
      assert opts[:budget] == 300_000
      assert opts[:run] == {:latest, 2}
      assert opts[:cache] == false
    end

    test "collects a repeatable option into a list, aliases included" do
      assert {:ok, opts, []} = parse(~w(--files a.ex -f b.ex))
      assert opts[:files] == ["a.ex", "b.ex"]
    end

    test "takes a default from the environment when the flag is absent" do
      assert {:ok, opts, []} = parse([], %{"JUGGERNAUT_FORMAT" => "agent"})
      assert opts[:format] == :agent
      assert {:ok, opts, []} = parse(~w(--format human), %{"JUGGERNAUT_FORMAT" => "agent"})
      assert opts[:format] == :human
    end

    test "an environment value listed in env_ignore that the option does not offer is ignored" do
      spec =
        put_in(@spec_, [:options, :format, :env_ignore], ["human", "agent", "markdown"])

      assert {:ok, opts, []} = Options.parse([], spec, %{"JUGGERNAUT_FORMAT" => "markdown"})
      assert opts[:format] == :human

      assert {:error, %Error{}} = Options.parse([], spec, %{"JUGGERNAUT_FORMAT" => "xml"})
    end

    test "an empty environment value is ignored" do
      assert {:ok, opts, []} = parse([], %{"JUGGERNAUT_FORMAT" => ""})
      assert opts[:format] == :human
    end

    test "an invalid environment value is a usage error naming the variable" do
      assert {:error, %Error{type: :usage, message: message}} =
               parse([], %{"JUGGERNAUT_FORMAT" => "xml"})

      assert message =~ "JUGGERNAUT_FORMAT"
      assert message =~ "human, agent"
    end

    test "--help and -h ask for help before anything is validated" do
      assert parse(~w(--help --lane nope)) == :help
      assert parse(~w(-h)) == :help
    end

    test "an unknown flag is a usage error naming it" do
      assert {:error, %Error{type: :usage, message: message}} = parse(~w(--bogus))
      assert message == "unknown option --bogus"
    end

    test "a flag missing its value or with a value of the wrong type is a usage error" do
      assert {:error, %Error{message: "invalid value for --max-mutants: \"x\""}} =
               parse(~w(--max-mutants x))

      assert {:error, %Error{message: "missing value for --since"}} = parse(~w(--since))
    end

    test "a value outside an enum lists the choices" do
      assert {:error, %Error{type: :usage, message: message}} = parse(~w(--lane fast))

      assert message ==
               "invalid value for --lane: expected one of inner, gate, release, got: fast"
    end

    test "zero is not a positive integer" do
      assert {:error, %Error{message: message}} = parse(~w(--max-mutants 0))
      assert message =~ "--max-mutants"
    end

    test "a malformed duration or run reference is a usage error" do
      assert {:error, %Error{message: message}} = parse(~w(--budget soon))
      assert message =~ "--budget"
      assert message =~ "90s, 5m or 1h"
      assert {:error, %Error{message: message}} = parse(~w(--run yesterday))
      assert message =~ "--run"
    end

    test "flags in an exclusive group cannot be combined" do
      assert {:error, %Error{type: :usage, message: message}} = parse(~w(--full --since main))
      assert message == "--since and --full cannot be combined"
    end

    test "positional argument counts are enforced" do
      spec = Keyword.put(@spec_, :positional, {1, 2})

      assert {:error, %Error{message: "expected 1 to 2 arguments, got 0"}} =
               Options.parse([], spec, %{})

      assert {:error, %Error{message: "expected 1 to 2 arguments, got 3"}} =
               Options.parse(~w(a b c), spec, %{})

      assert {:ok, _opts, ["a"]} = Options.parse(~w(a), spec, %{})

      exact = Keyword.put(@spec_, :positional, {1, 1})

      assert {:error, %Error{message: "expected 1 argument, got 0"}} =
               Options.parse([], exact, %{})

      none = Keyword.put(@spec_, :positional, {0, 0})

      assert {:error, %Error{message: "expected no arguments, got 1"}} =
               Options.parse(~w(a), none, %{})
    end
  end

  describe "cast_duration/1" do
    test "reads milliseconds, seconds, minutes, hours and a bare zero" do
      assert Options.cast_duration("250ms") == {:ok, 250}
      assert Options.cast_duration("90s") == {:ok, 90_000}
      assert Options.cast_duration("5m") == {:ok, 300_000}
      assert Options.cast_duration("1h") == {:ok, 3_600_000}
      assert Options.cast_duration("0") == {:ok, 0}
      assert {:error, _} = Options.cast_duration("1d")
      assert {:error, _} = Options.cast_duration("5")
    end
  end

  describe "cast_run_ref/1" do
    test "reads latest, latest~N and run ids" do
      assert Options.cast_run_ref("latest") == {:ok, {:latest, 0}}
      assert Options.cast_run_ref("latest~3") == {:ok, {:latest, 3}}

      assert Options.cast_run_ref("20261123T150102Z-7f3a") ==
               {:ok, {:id, "20261123T150102Z-7f3a"}}

      assert {:error, _} = Options.cast_run_ref("latest~")
      assert {:error, _} = Options.cast_run_ref("../etc")
    end

    test "an already cast reference passes through" do
      assert Options.cast_run_ref({:latest, 1}) == {:ok, {:latest, 1}}
    end
  end

  describe "requested_format/3" do
    @json_spec [options: [format: [type: {:enum, [:human, :json]}]]]

    test "finds --format in raw argv, else the environment, else human" do
      assert Options.requested_format(~w(--bogus --format agent), %{}, @spec_) == :agent
      assert Options.requested_format(~w(--format=json), %{}, @json_spec) == :json
      assert Options.requested_format([], %{"JUGGERNAUT_FORMAT" => "agent"}, @spec_) == :agent
      assert Options.requested_format(~w(--format xml), %{}, @spec_) == :human
      assert Options.requested_format([], %{}, @spec_) == :human
    end

    test "a format the task does not offer is human, from argv or the environment" do
      assert Options.requested_format([], %{"JUGGERNAUT_FORMAT" => "agent"}, @json_spec) ==
               :human

      assert Options.requested_format(~w(--format agent), %{}, @json_spec) == :human
      assert Options.requested_format(~w(--format json), %{}, options: [lane: []]) == :human
    end
  end

  describe "docs/1" do
    test "renders one line per flag with its default" do
      docs = Options.docs(@spec_)
      assert docs =~ "  * `--lane inner|gate|release` - Preset. Default: `gate`."
      assert docs =~ "  * `--files VALUE` - Files. Repeatable."
      assert docs =~ "  * `--no-cache`"
    end
  end
end
