defmodule JuggernautTest do
  use ExUnit.Case, async: true

  alias Juggernaut.Config

  test "reports the version declared in mix.exs" do
    assert Juggernaut.version() == Mix.Project.config()[:version]
    assert {:ok, %Version{}} = Version.parse(Juggernaut.version())
  end

  @tag tmp_dir: Juggernaut.TestPaths.tmp_dir_tag()
  test "run/1 and check/2 run a project; check needs a recorded run", %{tmp_dir: dir} do
    File.mkdir_p!(Path.join(dir, "lib"))
    {:ok, config} = Config.load(dir, %{})
    request = %{root: dir, config: config, env: %{}}

    assert {:error, %Juggernaut.Error{type: :usage}} = Juggernaut.check(["abcd"], request)

    assert {:ok, run} =
             Juggernaut.run(
               Map.merge(request, %{lane: :gate, scope: %{kind: :full, ref: nil, files: []}})
             )

    assert run.summary.verdict == :pass and run.mutants == []
    assert {:error, %Juggernaut.Error{message: message}} = Juggernaut.check(["abcd"], request)
    assert message == ~s(unknown mutant id "abcd")
  end

  @tag tmp_dir: Juggernaut.TestPaths.tmp_dir_tag()
  test "run/1 and check/2 answer a usage error for a missing or unknown key", %{tmp_dir: dir} do
    File.mkdir_p!(Path.join(dir, "lib"))
    {:ok, config} = Config.load(dir, %{})
    scope = %{kind: :full, ref: nil, files: []}

    assert {:error, %Juggernaut.Error{type: :usage, message: missing}} =
             Juggernaut.run(%{root: dir, config: config, scope: scope})

    assert missing =~ "required :lane option not found"

    assert {:error, %Juggernaut.Error{type: :usage, message: unknown}} =
             Juggernaut.run(%{
               root: dir,
               config: config,
               lane: :gate,
               scope: scope,
               max_mutant: 1
             })

    assert unknown =~ "unknown options [:max_mutant]"

    assert {:error, %Juggernaut.Error{type: :usage, message: check_missing}} =
             Juggernaut.check(["abcd"], %{config: config})

    assert check_missing =~ "required :root option not found"
    refute File.exists?(Path.join(dir, "_build"))
  end

  test "check/2 answers a usage error for a request that is not a map" do
    for request <- [[root: "."], nil] do
      assert {:error, %Juggernaut.Error{type: :usage, message: message}} =
               Juggernaut.check(["abcd"], request)

      assert message == "invalid request: expected a map, got: #{inspect(request)}"
    end
  end
end
