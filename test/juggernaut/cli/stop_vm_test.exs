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
             "ready\nerror: mix signal_demo was stopped by SIGTERM " <>
               "(exit 143, which is never a verdict)\n"
  end

  test "SIGQUIT ends it with 131", %{tmp_dir: dir} do
    assert {131, output} = dir |> up(main("wait")) |> ChildVm.stop("QUIT")
    assert output =~ "was stopped by SIGQUIT (exit 131, which is never a verdict)\n"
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
    refute output =~ "stopped by"
  end

  # A failed gate whose VM is still ending: without the trap this is 0, a pass.
  test "a signal after a task that failed, while an at_exit hook runs, is not 0",
       %{tmp_dir: dir} do
    hook = "System.at_exit(fn 1 -> IO.puts(\"ready\"); Process.sleep(5_000) end)\n"

    for {signal, status} <- [{"TERM", 143}, {"QUIT", 131}] do
      assert {^status, _output} = dir |> up(hook <> main("fail")) |> ChildVm.stop(signal)
    end
  end

  # A halt that flushed would wait for the reader for ever.
  @tag timeout: 30_000
  test "a stdout that is full and that nobody reads does not hold up the end", %{tmp_dir: dir} do
    vm = dir |> ChildVm.unread(main("flood")) |> ChildVm.until("full\n")
    assert {143, output} = ChildVm.stop(vm, "TERM")
    assert output =~ "was stopped by SIGTERM"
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

  # The server drops the job of a client that goes away before it starts.
  test "a stopped client whose run still waited says that it did not start", %{tmp_dir: dir} do
    File.mkdir_p!(Path.join(dir, "lib"))
    up(dir, main("serve"), "serving")
    attached = "Mix.Tasks.Juggernaut.run([\"wait\"])"
    up(dir, attached)
    queued = "juggernaut: queued on the server, 1 ahead"

    assert {143, output} = dir |> up(attached, queued) |> ChildVm.stop("TERM")

    assert output ==
             queued <>
               "\nerror: mix juggernaut was stopped by SIGTERM (exit 143) while it waited for " <>
               "the server: its run did not start\n"
  end

  # The server goes on with the job of a client that is gone.
  test "a stopped client of a server says that the server may still finish the run",
       %{tmp_dir: dir} do
    File.mkdir_p!(Path.join(dir, "lib"))
    up(dir, main("serve"), "serving")
    # Its --output is the server's to delete and to write: the client leaves it alone.
    output_file = Path.join(dir, "run.json")
    File.write!(output_file, "the previous run's document")
    argv = ["wait", "--output", output_file]
    # The task itself, as `mix` runs it: it goes through `CLI.main/2`.
    attached = "Mix.Tasks.Juggernaut.run(#{inspect(argv)})"

    assert {143, output} = dir |> up(attached) |> ChildVm.stop("TERM")

    assert output ==
             "ready\nerror: mix juggernaut was stopped by SIGTERM (exit 143); the server it was " <>
               "attached to may still finish the run\n"

    assert {:ok, %{"status" => %{"running" => "wait" <> _}}} = Client.request(dir, "status", %{})
    assert File.read!(output_file) == "the previous run's document"
  end
end
