defmodule Mix.Tasks.JuggernautAttachTest do
  @moduledoc """
  `mix juggernaut` and `mix juggernaut.check` attached to a running server whose jobs run
  a fake task (`Juggernaut.FakeServerTask`), HOL-156: the job's exit code is the task's,
  and `--no-server` keeps a run off the server.
  """
  # Mix.shell/1 is global, so these tests run serially.
  use Juggernaut.UnitCase, async: false

  alias Juggernaut.CLI
  alias Juggernaut.FakeServerTask
  alias Juggernaut.Server
  alias Mix.Tasks.Juggernaut, as: RunTask
  alias Mix.Tasks.Juggernaut.Check

  @moduletag :tmp

  setup {Juggernaut.TestProcesses, :reap_on_exit}

  setup %{tmp_dir: root} do
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(Mix.Shell.IO) end)
    File.mkdir_p!(Path.join(root, "lib"))

    {:ok, _server} =
      Server.start(
        root: root,
        env: %{},
        idle_timeout_ms: 0,
        tasks: %{"run" => FakeServerTask, "check" => FakeServerTask}
      )

    test = self()
    %{ctx: %{env: FakeServerTask.env(test), root: root, progress: &send(test, {:progress, &1})}}
  end

  test "a run attached to the server ends with its job's exit code", %{ctx: ctx} do
    assert CLI.run(RunTask, ["exit", "2"], ctx) == 2
    assert_received {:job, _pid, ["exit", "2"]}
  end

  test "a check attached to the server ends with its job's exit code", %{ctx: ctx} do
    assert CLI.run(Check, ["exit", "1"], ctx) == 1
    assert_received {:job, _pid, ["exit", "1"]}
  end

  test "--no-server keeps a run off the running server", %{ctx: ctx} do
    # The run is this process's own, and the server holds the checkout lock.
    assert CLI.run(RunTask, ["--no-server"], ctx) == 3
    refute_received {:job, _pid, _args}
  end

  test "--no-server keeps a check off the running server", %{ctx: ctx} do
    assert CLI.run(Check, ["--no-server", "4be1c09"], ctx) in 2..3
    refute_received {:job, _pid, _args}
  end
end
