defmodule JuggernautTest do
  use ExUnit.Case, async: true

  alias Juggernaut.Config

  test "reports the version declared in mix.exs" do
    assert Juggernaut.version() == Mix.Project.config()[:version]
    assert {:ok, %Version{}} = Version.parse(Juggernaut.version())
  end

  @tag :tmp_dir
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
end
