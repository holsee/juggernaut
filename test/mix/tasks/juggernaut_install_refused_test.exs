defmodule Mix.Tasks.Juggernaut.Install.RefusedTest do
  # It reads AGENTS.md in the current directory, so it changes directory: not async.
  use Juggernaut.UnitCase, async: false

  @moduletag :tmp

  test "exits 2 when the AGENTS.md here is refused, else does nothing", %{tmp_dir: root} do
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(Mix.Shell.IO) end)

    File.cd!(root, fn ->
      assert Mix.Tasks.Juggernaut.Install.Refused.run([]) == :ok

      File.write!("AGENTS.md", "<!-- juggernaut:start -->\nmine\n<!-- juggernaut:end -->\n")
      assert catch_exit(Mix.Tasks.Juggernaut.Install.Refused.run([])) == {:shutdown, 2}
    end)

    assert_received {:mix_shell, :error, ["AGENTS.md: not changed" <> _rest]}
  end
end
