defmodule Juggernaut.Install.WithoutIgniterTest do
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Install
  alias Juggernaut.Install.WithoutIgniter

  @moduletag :tmp

  defp infos do
    receive do
      {:mix_shell, :info, [line]} -> [line | infos()]
    after
      0 -> []
    end
  end

  test "--agents writes the AGENTS.md section and the skill, and says what changed",
       %{tmp_dir: root} do
    assert :ok = WithoutIgniter.run(["--agents"], root, Mix.Shell.Process)
    assert infos() == ["AGENTS.md: created", "#{Install.skill_path()}: created"]

    assert File.read!(Path.join(root, "AGENTS.md")) == Install.agents(nil)

    assert File.read!(Path.join(root, Install.skill_path())) ==
             File.read!("skills/juggernaut/SKILL.md")

    assert :ok = WithoutIgniter.run(["--agents"], root, Mix.Shell.Process)
    assert infos() == ["AGENTS.md: unchanged", "#{Install.skill_path()}: unchanged"]
  end

  for argv <- [[], ["--agents", "--from-mutare"], ["--from-mutare"], ["--agent"]] do
    test "#{inspect(argv)} needs Igniter: it says how to get it and exits 2", %{tmp_dir: root} do
      assert catch_exit(WithoutIgniter.run(unquote(argv), root, Mix.Shell.Process)) ==
               {:shutdown, 2}

      assert_received {:mix_shell, :error, [message]}
      assert message == Install.igniter_missing_message()
      assert infos() == []
      assert File.ls!(root) == []
    end
  end
end
