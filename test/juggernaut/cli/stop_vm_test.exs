defmodule Juggernaut.CLI.StopVmTest do
  @moduledoc """
  A task stopped by a signal, in a VM of its own: `Juggernaut.CLI.main/2` with the real
  trap and the real halt. Exit 0 means "gate passed", and the VM's own handlers exit 0 on
  SIGTERM and SIGQUIT, so the status of the whole VM is what counts here. The rest of
  `Juggernaut.CLI.Stop` is tested without signals in `stop_test.exs`.
  """
  # Mix.shell/1 is global, so these tests run serially.
  use Juggernaut.UnitCase, async: false

  alias Juggernaut.ChildVm
  alias Juggernaut.CLI
  alias Juggernaut.Server.Client
  alias Juggernaut.Store
  alias Juggernaut.Store.Layout
  alias Mix.Tasks.SignalDemo

  @moduletag :tmp
  @moduletag :child_vm

  defp main(arg), do: "Juggernaut.CLI.main(#{inspect(SignalDemo)}, [#{inspect(arg)}])"

  # A VM running `code`, once it has printed `line`.
  defp up(dir, code, line \\ "ready"),
    do: dir |> ChildVm.elixir(code) |> ChildVm.until(line <> "\n")

  test "SIGTERM ends a task's VM with 143, never 0, and says so", %{tmp_dir: dir} do
    assert {143, output} = dir |> up(main("wait")) |> ChildVm.stop("TERM")

    assert output ==
             "ready\nerror: mix signal_demo was stopped by SIGTERM and gave no verdict (exit 143)\n"
  end

  test "SIGQUIT ends it with 131", %{tmp_dir: dir} do
    assert {131, output} = dir |> up(main("wait")) |> ChildVm.stop("QUIT")
    assert output =~ "was stopped by SIGQUIT and gave no verdict (exit 131)\n"
  end

  test "the checkout lock of a stopped run is gone", %{tmp_dir: dir} do
    lock = dir |> Store.root() |> Layout.lock_file()
    vm = up(dir, main("lock"))
    assert File.exists?(lock)
    assert {143, _output} = ChildVm.stop(vm, "TERM")
    refute File.exists?(lock)
  end

  # `mix do juggernaut.explain ID, other`: the VM's own handler answers again, with its 0.
  test "a task that has ended leaves signals as they were", %{tmp_dir: dir} do
    code = main("done") <> "\nIO.puts(\"ready\")\nProcess.sleep(:infinity)"
    assert {0, output} = dir |> up(code) |> ChildVm.stop("TERM")
    refute output =~ "no verdict"
  end

  test "a server stopped during a client's run ends the client with exit 3", %{tmp_dir: dir} do
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(Mix.Shell.IO) end)
    # The server loads the config of each job: `paths` is `lib` by default.
    File.mkdir_p!(Path.join(dir, "lib"))
    vm = up(dir, main("serve"), "serving")
    ctx = %{env: %{}, root: dir}
    run = Task.async(fn -> CLI.run(Mix.Tasks.Juggernaut, ["wait"], ctx) end)

    # The job runs in the server's VM; what it prints comes to the client's shell.
    assert_receive {:mix_shell, :info, ["ready"]}, 10_000
    assert {143, _output} = ChildVm.stop(vm, "TERM")
    assert Task.await(run) == 3
    assert_received {:mix_shell, :error, ["error: lost the server connection: :closed"]}
  end

  # The server goes on with the job of a client that is gone, so this is not "no verdict".
  test "a stopped client of a server says that the server may still finish the run",
       %{tmp_dir: dir} do
    File.mkdir_p!(Path.join(dir, "lib"))
    up(dir, main("serve"), "serving")
    # Its --output is the server's to delete and to write: the client leaves it alone.
    output_file = Path.join(dir, "run.json")
    File.write!(output_file, "the previous run's document")
    argv = ["wait", "--output", output_file]
    attached = "Juggernaut.CLI.main(Mix.Tasks.Juggernaut, #{inspect(argv)})"

    assert {143, output} = dir |> up(attached) |> ChildVm.stop("TERM")

    assert output ==
             "ready\nerror: mix juggernaut was stopped by SIGTERM (exit 143); the server it was " <>
               "attached to may still finish the run\n"

    assert {:ok, %{"status" => %{"running" => "wait" <> _}}} = Client.request(dir, "status", %{})
    assert File.read!(output_file) == "the previous run's document"
  end
end
