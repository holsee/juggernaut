defmodule Juggernaut.Server.ClientTest do
  # Mix.shell/1 is global, so these tests run serially.
  use Juggernaut.UnitCase, async: false

  @moduletag :tmp

  alias Juggernaut.CLI
  alias Juggernaut.Server
  alias Juggernaut.Server.Client
  alias Juggernaut.Server.Protocol
  alias Mix.Tasks.Juggernaut, as: RunTask
  alias Mix.Tasks.Juggernaut.Check

  setup {Juggernaut.TestProcesses, :reap_on_exit}

  setup %{tmp_dir: dir} do
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(Mix.Shell.IO) end)
    %{ctx: %{env: %{}, root: dir, progress: fn _line -> :ok end}}
  end

  # A server for `root` that takes one request, then drops the connection.
  defp dropping_server(root) do
    {:ok, listen} = :gen_tcp.listen(0, Protocol.socket_opts() ++ [ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listen)
    {address, token} = Server.files(root)
    File.mkdir_p!(Path.dirname(address))
    File.write!(address, Jason.encode!(%{port: port}))
    File.write!(token, "secret")

    test = self()

    spawn_link(fn ->
      {:ok, socket} = :gen_tcp.accept(listen)
      {:ok, _request} = :gen_tcp.recv(socket, 0)
      :ok = :gen_tcp.close(socket)
      send(test, :dropped)
    end)

    listen
  end

  defp shell(kind) do
    receive do
      {:mix_shell, ^kind, [message]} -> [message | shell(kind)]
    after
      0 -> []
    end
  end

  test "attach/3 returns the dropped connection as a retryable server error", %{ctx: ctx} do
    dropping_server(ctx.root)

    assert {:error, %Juggernaut.Error{category: "server", retry: true} = error} =
             Client.attach("run", [], ctx)

    assert error.message =~ "lost the server connection"
    # The server says so after it closes the socket, which the client may see first.
    assert_receive :dropped, 5_000
  end

  for {task, argv} <- [{RunTask, []}, {Check, ["4be1c09"]}],
      format <- ~w(agent json) do
    test "#{inspect(task)} --format #{format}: a dropped connection is one error document",
         %{ctx: ctx} do
      dropping_server(ctx.root)
      argv = unquote(argv) ++ ["--format", unquote(format)]
      assert CLI.run(unquote(task), argv, ctx) == 3

      assert [json] = shell(:info)

      assert %{
               "kind" => "error",
               "exit_code" => 3,
               "error" => %{
                 "type" => "infrastructure",
                 "category" => "server",
                 "retry" => true,
                 "message" => "lost the server connection: " <> _
               }
             } = Jason.decode!(json)

      assert ["error: lost the server connection: " <> _, "category: server; a retry can help"] =
               shell(:error)
    end
  end

  test "in the human format the error is on stderr only", %{ctx: ctx} do
    dropping_server(ctx.root)
    assert CLI.run(RunTask, [], ctx) == 3
    assert shell(:info) == []
    assert ["error: lost the server connection: " <> _, "category: server; " <> _] = shell(:error)
  end

  test "a watch whose run loses the server says why and keeps on", %{ctx: ctx} do
    File.mkdir_p!(Path.join(ctx.root, "lib"))
    dropping_server(ctx.root)
    notify = fn _snapshot -> File.write!(Path.join(ctx.root, "lib/a.ex"), "# a\n") end
    opts = [runs: 1, poll_ms: 20, debounce_ms: 20, notify: notify]
    {:ok, config} = RunTask.watch_config(ctx)

    assert RunTask.watch_loop([], Map.put(ctx, :watch_opts, opts), config) == :ok

    assert ["error: lost the server connection: " <> _, "category: server; a retry can help"] =
             shell(:error)
  end

  test "with --output the error is written there too", %{ctx: ctx} do
    dropping_server(ctx.root)
    path = Path.join(ctx.root, "run.json")
    assert CLI.run(RunTask, ["--format", "agent", "--output", path], ctx) == 3
    assert [json] = shell(:info)
    assert File.read!(path) == json <> "\n"
  end

  describe "the client's own work (HOL-153)" do
    alias Juggernaut.FakeServerTask

    defp fake_server(root) do
      # The server loads the project's config for each request, which needs its paths.
      File.mkdir_p!(Path.join(root, "lib"))

      {:ok, server} =
        Server.start(
          root: root,
          env: %{},
          idle_timeout_ms: 0,
          tasks: %{"run" => FakeServerTask, "check" => FakeServerTask}
        )

      server
    end

    test "print/2 shows each kind of frame where it belongs", %{ctx: ctx} do
      test = self()
      ctx = Map.put(ctx, :progress, &send(test, {:progress, &1}))

      assert Client.print(%{"out" => "stdout", "data" => "\nkept \n\n"}, ctx) == :ok
      assert shell(:info) == ["\nkept "]

      assert Client.print(%{"out" => "stderr", "data" => "one\ntwo\n"}, ctx) == :ok
      assert_received {:progress, "one"}
      assert_received {:progress, "two"}
      refute_received {:progress, _line}

      assert Client.print(%{"queued" => 0}, ctx) == :ok
      assert Client.print(%{"queued" => 3}, ctx) == :ok
      assert_received {:progress, "juggernaut: queued on the server, 3 ahead"}
      refute_received {:progress, _line}

      # An error frame is the task's to report (`attach/3` returns it), in its format.
      assert Client.print(%{"error" => "refused", "exit" => 2}, ctx) == :ok
      assert Client.print(%{"exit" => 0}, ctx) == :ok
      assert {shell(:info), shell(:error)} == {[], []}
    end

    test "print/2 without a progress function writes stderr itself", %{ctx: ctx} do
      ctx = Map.delete(ctx, :progress)

      assert ExUnit.CaptureIO.capture_io(:stderr, fn ->
               assert Client.print(%{"out" => "stderr", "data" => "raw\n"}, ctx) == :ok
             end) == "raw\n"
    end

    test "attach/3 sends the argv and the client's variables, relays the job, and returns " <>
           "its code",
         %{ctx: ctx} do
      fake_server(ctx.root)
      test = self()
      ctx = %{ctx | env: FakeServerTask.env(test), progress: &send(test, {:progress, &1})}

      assert Client.attach("run", ["say", "out", "err"], ctx) == {:attached, 0}
      assert_received {:job, _pid, ["say", "out", "err"]}
      assert shell(:info) == ["out"]
      assert_received {:progress, "err"}

      assert Client.attach("check", ["exit", "2"], ctx) == {:attached, 2}
    end

    # Every way a run on the server ends by itself is told in the client's format and in
    # its --output, so an empty file means that the run left no result.
    defp error_document(path) do
      assert [json] = shell(:info)
      assert File.read!(path) == json <> "\n"
      assert %{"kind" => "error", "exit_code" => code, "error" => error} = Jason.decode!(json)
      {code, error}
    end

    defp with_output(root) do
      path = Path.join(root, "run.json")
      File.write!(path, "the previous run's document")
      {path, ["--format", "agent", "--output", path]}
    end

    # The client may be killed while it waits: nothing else would take the old pass away.
    test "the client empties --output before it asks", %{ctx: ctx} do
      test = self()
      fake_server(ctx.root)
      ctx = %{ctx | env: FakeServerTask.env(test), progress: &send(test, {:progress, &1})}
      {path, flags} = with_output(ctx.root)
      client = Task.async(fn -> CLI.run(RunTask, ["wait" | flags], ctx) end)
      assert_receive {:job, job, ["wait"]}, 5_000
      assert File.read!(path) == ""

      # The fake job wrote nothing, so this is what a later client asking does to the file.
      File.write!(path, "the first run's document")
      second = Task.async(fn -> CLI.run(RunTask, ["exit", "0" | flags], ctx) end)
      assert_receive {:progress, "juggernaut: queued on the server, 1 ahead"}, 5_000
      assert File.read!(path) == ""
      File.write!(path, "the first run's document")
      send(job, :go)
      assert {Task.await(client), Task.await(second)} == {0, 0}
      assert File.read!(path) == "the first run's document"
    end

    test "a client whose --output cannot be emptied does not ask", %{ctx: ctx} do
      fake_server(ctx.root)
      ctx = %{ctx | env: FakeServerTask.env(self())}
      assert CLI.run(RunTask, ["say", "--output", "/proc/sys/kernel/ostype"], ctx) == 3
      assert ["error: cannot write /proc/sys/kernel/ostype: " <> _, _category] = shell(:error)
      refute_received {:job, _pid, _args}
    end

    test "a watch empties --output before each change's run", %{ctx: ctx} do
      fake_server(ctx.root)
      ctx = %{ctx | env: FakeServerTask.env(self())}
      {path, flags} = with_output(ctx.root)
      notify = fn _snapshot -> File.write!(Path.join(ctx.root, "lib/a.ex"), "# a\n") end
      opts = [runs: 1, poll_ms: 20, debounce_ms: 20, notify: notify]
      watching = Map.put(ctx, :watch_opts, opts)

      assert CLI.run(RunTask, ["exit", "0", "--watch" | flags], watching) == 0
      assert_received {:job, _pid, ["exit", "0"]}
      assert File.read!(path) == ""

      # One that cannot be emptied is said, its run is not asked for and the watch goes on.
      File.rm!(Path.join(ctx.root, "lib/a.ex"))
      {:ok, config} = RunTask.watch_config(ctx)
      unwritable = "/proc/sys/kernel/ostype"
      assert RunTask.watch_loop(["exit", "0"], watching, config, unwritable) == :ok
      refute_received {:job, _pid, _args}
      assert ["error: cannot write " <> _, "category: filesystem; " <> _] = shell(:error)
    end

    test "a watch of dry runs, which write no document, leaves --output", %{ctx: ctx} do
      fake_server(ctx.root)
      {path, flags} = with_output(ctx.root)
      notify = fn _snapshot -> File.write!(Path.join(ctx.root, "lib/a.ex"), "# a\n") end
      opts = [runs: 1, poll_ms: 20, debounce_ms: 20, notify: notify]
      ctx = Map.merge(ctx, %{env: FakeServerTask.env(self()), watch_opts: opts})

      assert CLI.run(RunTask, ["exit", "0", "--watch", "--dry-run" | flags], ctx) == 0
      assert_received {:job, _pid, ["exit", "0"]}
      assert File.read!(path) == "the previous run's document"
    end

    test "a server that stops during the run is an error document, --output included",
         %{ctx: ctx} do
      server = fake_server(ctx.root)
      ctx = %{ctx | env: FakeServerTask.env(self())}
      {path, flags} = with_output(ctx.root)
      client = Task.async(fn -> CLI.run(RunTask, ["wait" | flags], ctx) end)
      assert_receive {:job, job, ["wait"]}, 5_000
      Server.stop(server)

      assert Task.await(client) == 3
      assert {3, %{"category" => "server", "retry" => true} = error} = error_document(path)
      assert error["message"] == "the server stopped"
      assert shell(:error) == ["error: the server stopped", "category: server; a retry can help"]

      # The job outlives its server: left waiting, it is drift in a mutation worker.
      ref = Process.monitor(job)
      send(job, :go)
      assert_receive {:DOWN, ^ref, :process, ^job, _reason}, 5_000
    end

    @tag :capture_log
    test "a job that crashes is an error document, --output included", %{ctx: ctx} do
      fake_server(ctx.root)
      ctx = %{ctx | env: FakeServerTask.env(self())}
      {path, flags} = with_output(ctx.root)

      assert CLI.run(RunTask, ["crash" | flags], ctx) == 3
      assert {3, %{"category" => "server"} = error} = error_document(path)
      assert error["message"] == "the run crashed on the server: :crashed"
      assert ["error: the run crashed on the server: :crashed", "category: " <> _] = shell(:error)
    end

    @tag :capture_log
    test "a crash of many lines is told by its first", %{ctx: ctx} do
      fake_server(ctx.root)
      ctx = %{ctx | env: FakeServerTask.env(self())}
      assert CLI.run(RunTask, ["crash", "call"], ctx) == 3
      assert [error, "category: " <> _] = shell(:error)

      assert error ==
               "error: the run crashed on the server: " <>
                 "exited in: GenServer.call(:pool, :checkout, 5000)"
    end

    test "a run the server refuses before it is queued writes --output too", %{ctx: ctx} do
      File.mkdir_p!(Path.join(ctx.root, "lib"))
      File.write!(Path.join(ctx.root, ".juggernaut.exs"), ~s([refuse_env: ["JG_SECRET"]]))
      {path, flags} = with_output(ctx.root)
      {:ok, server} = Server.start(root: ctx.root, env: %{}, idle_timeout_ms: 0)
      on_exit(fn -> Server.stop(server) end)

      assert CLI.run(RunTask, flags, %{ctx | env: %{"JG_SECRET" => "x"}}) == 2
      assert {2, %{"message" => message}} = error_document(path)
      assert message =~ "JG_SECRET"
    end

    test "a request with a bad token is a usage error in the client's format", %{ctx: ctx} do
      fake_server(ctx.root)
      {_address, token} = Server.files(ctx.root)
      File.write!(token, "another")
      {path, flags} = with_output(ctx.root)
      assert CLI.run(RunTask, flags, ctx) == 2
      assert {2, %{"type" => "usage", "message" => "invalid token"}} = error_document(path)
      assert shell(:error) == ["error: invalid token"]
    end

    # What a stopped client says rests on this (`Juggernaut.CLI.Stop`): the server's VM
    # goes on with the run only when it is another VM.
    test "stage/1 says where a run is on a server of another VM", %{ctx: ctx} do
      test = self()
      fake_server(ctx.root)
      ctx = %{ctx | env: FakeServerTask.env(test), progress: &send(test, {:progress, &1})}
      {address, _token} = Server.files(ctx.root)
      own = File.read!(address)
      other = own |> Jason.decode!() |> Map.put("os_pid", "1") |> Jason.encode!()

      run = fn ->
        Task.async(fn -> {Client.attach("run", ["wait"], ctx), Client.stage(self())} end)
      end

      for {file, waiting, running} <- [{own, nil, nil}, {other, :waiting, :running}] do
        File.write!(address, file)
        first = run.()
        assert_receive {:job, job, ["wait"]}, 5_000
        second = run.()
        assert_receive {:progress, "juggernaut: queued on the server, 1 ahead"}, 5_000
        assert {Client.stage(first.pid), Client.stage(second.pid)} == {running, waiting}

        send(job, :go)
        assert Task.await(first) == {{:attached, 0}, nil}
        assert_receive {:job, job, ["wait"]}, 5_000
        # The job starts before its client has read that it did.
        assert eventually(fn -> Client.stage(second.pid) == running end)
        send(job, :go)
        assert Task.await(second) == {{:attached, 0}, nil}
        assert Client.stage(second.pid) == nil
      end
    end

    defp eventually(check, tries \\ 200) do
      check.() or (tries > 0 and Process.sleep(10) == :ok and eventually(check, tries - 1))
    end

    test "an address file whose port is not a number, or whose token is gone, is no server",
         %{ctx: ctx} do
      {address, token} = Server.files(ctx.root)
      File.mkdir_p!(Path.dirname(address))
      File.write!(address, ~s({"port": "4000"}))
      File.write!(token, "secret\n")
      assert Client.address(ctx.root) == :none

      File.write!(address, ~s({"port": 4000}))
      assert Client.address(ctx.root) == {:ok, %{port: 4000, token: "secret"}}

      File.rm!(token)
      assert Client.address(ctx.root) == :none
    end

    test "a server that no longer listens is no server", %{ctx: ctx} do
      {:ok, listen} = :gen_tcp.listen(0, Protocol.socket_opts() ++ [ip: {127, 0, 0, 1}])
      {:ok, port} = :inet.port(listen)
      :ok = :gen_tcp.close(listen)
      {address, token} = Server.files(ctx.root)
      File.mkdir_p!(Path.dirname(address))
      File.write!(address, Jason.encode!(%{port: port}))
      File.write!(token, "secret")

      assert Client.request(ctx.root, "status", %{}) == :none
      assert Client.attach("run", [], ctx) == :none
    end
  end
end
