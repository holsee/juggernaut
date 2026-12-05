defmodule Mix.Tasks.Juggernaut.InstallRunTest do
  # The task's run/1 reads and writes the current directory: not async.
  use Juggernaut.UnitCase, async: false

  alias Juggernaut.Install
  alias Mix.Tasks.Juggernaut.Install, as: Task

  # Igniter.Mix.Task.run/1 compiles the current project: inside a mutation worker that is
  # the sandbox the worker runs on, so these tests stay out of self-run workers.
  @moduletag :tmp
  @moduletag :harness

  @mix_exs """
  defmodule Test.MixProject do
    use Mix.Project
    def project, do: [app: :test, version: "0.1.0", deps: []]
  end
  """

  @edited "# Rules\n\n<!-- juggernaut:start -->\nmine\n<!-- juggernaut:end -->\n"

  setup do
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(Mix.Shell.IO) end)
  end

  # L1 of the 0.5.2 review: Igniter exits 0 on the refusal's warning, so run/1 exits 2
  # once Igniter has written the other files.
  test "--agents over a refused AGENTS.md writes the rest, keeps it and exits 2",
       %{tmp_dir: root} do
    File.write!(Path.join(root, "mix.exs"), @mix_exs)
    File.write!(Path.join(root, "AGENTS.md"), @edited)

    File.cd!(root, fn ->
      assert catch_exit(Task.run(["--agents", "--yes"])) == {:shutdown, 2}
    end)

    assert File.read!(Path.join(root, "AGENTS.md")) == @edited
    assert File.read!(Path.join(root, Install.skill_path())) == Install.skill()
    assert File.exists?(Path.join(root, ".juggernaut.exs"))
  end

  test "without --agents a refused AGENTS.md is not looked at", %{tmp_dir: root} do
    File.write!(Path.join(root, "mix.exs"), @mix_exs)
    File.write!(Path.join(root, "AGENTS.md"), @edited)
    File.cd!(root, fn -> Task.run(["--yes"]) end)
    assert File.read!(Path.join(root, "AGENTS.md")) == @edited
    assert File.exists?(Path.join(root, ".juggernaut.exs"))
  end
end
