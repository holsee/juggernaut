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
    assert_received :dropped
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
end
