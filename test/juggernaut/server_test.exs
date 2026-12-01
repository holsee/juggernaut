defmodule Juggernaut.ServerTest do
  @moduledoc """
  `mix juggernaut.server` end to end on a git copy of `test/fixtures/plain_lib` (S1):
  attached runs against a standalone one, one pool only, the token, `refuse_env` per
  request, the FIFO queue, `check` through the server, `--watch`, and the idle timeout.
  The steps run once, in order, in `setup_all`; the tests read their outcomes.
  """
  # Mix.shell/1 is global, so these tests run serially.
  use Juggernaut.IntegrationCase, async: false

  @moduletag :e2e

  alias Juggernaut.CLI
  alias Juggernaut.FixtureProject
  alias Juggernaut.PoolHelpers
  alias Juggernaut.Server
  alias Juggernaut.Server.Client
  alias Juggernaut.Server.Protocol
  alias Mix.Tasks.Juggernaut, as: RunTask
  alias Mix.Tasks.Juggernaut.Server, as: ServerTask

  @moduletag timeout: 900_000
  @moduletag capture_log: true

  @core "lib/plain_lib/core.ex"
  @argv ["--files", @core | ~w(--workers 2 --seed 7 --no-cache --format agent)]

  setup_all do
    root = FixtureProject.copy!("plain_lib", "server_plain_lib", git: true)
    cover = PoolHelpers.cover_root!("server_plain_lib")
    Mix.shell(Mix.Shell.Process)
    parent = self()

    ctx = %{
      env: %{},
      root: root,
      deps_path: Mix.Project.deps_path(),
      worker_opts: PoolHelpers.cover_opts(cover),
      progress: fn line -> send(parent, {:progress, line}) end
    }

    on_exit(fn ->
      Mix.shell(Mix.Shell.IO)
      PoolHelpers.import_cover(cover)
    end)

    standalone = run(Mix.Tasks.Juggernaut, ["--no-server" | @argv], ctx)

    {:ok, server} =
      Server.start(ServerTask.server_opts([idle_timeout: 0, workers: 2], ctx))

    attached = run(Mix.Tasks.Juggernaut, @argv, ctx)
    after_first = Server.status(server)
    again = run(Mix.Tasks.Juggernaut, @argv, ctx)
    after_second = Server.status(server)

    second_server = run(Mix.Tasks.Juggernaut.Server, [], ctx)
    no_server = run(Mix.Tasks.Juggernaut, ["--no-server" | @argv], ctx)
    refused = run(Mix.Tasks.Juggernaut, @argv, %{ctx | env: %{"ANTHROPIC_API_KEY" => "sk-x"}})
    bad_token = raw(root, "not-the-token")

    survived = survivor(again)
    check = run(Mix.Tasks.Juggernaut.Check, [survived, "--format", "agent"], ctx)

    queue = concurrent(root, ctx)

    watch = watch(root, ctx)
    after_watch = Server.status(server)
    {configured, after_config} = config_change(root, server, ctx)
    Server.stop(server)

    %{
      root: root,
      standalone: standalone,
      attached: attached,
      again: again,
      after_first: after_first,
      after_second: after_second,
      second_server: second_server,
      no_server: no_server,
      refused: refused,
      bad_token: bad_token,
      survived: survived,
      check: check,
      queue: queue,
      watch: watch,
      after_watch: after_watch,
      configured: configured,
      after_config: after_config,
      idle: idle(ctx)
    }
  end

  defp run(task, argv, ctx) do
    code = CLI.run(task, argv, ctx)
    {code, drain(:info), drain(:error)}
  end

  defp drain(kind) do
    receive do
      {:mix_shell, ^kind, [message]} -> [message | drain(kind)]
    after
      0 -> []
    end
  end

  defp document({_code, [json], _err}), do: Jason.decode!(json)

  defp survivor(outcome) do
    outcome
    |> document()
    |> Map.fetch!("survivors")
    |> Enum.find(&(&1["status"] == "survived"))
    |> Map.fetch!("id")
  end

  # A request with another token, straight on the socket.
  defp raw(root, token) do
    {:ok, %{port: port}} = Client.address(root)
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, Protocol.socket_opts())
    :ok = :gen_tcp.send(socket, Protocol.request("status", token))
    {:ok, frame} = :gen_tcp.recv(socket, 0, 5_000)
    :gen_tcp.close(socket)
    Jason.decode!(frame)
  end

  # Two runs sent at once: the second waits behind the first, and is told so.
  defp concurrent(root, ctx) do
    argv = ["--files", "lib/plain_lib/text.ex", "--format", "agent"]
    fields = Map.put(Protocol.client_env(ctx.env), "argv", argv)
    parent = self()

    send_run = fn tag ->
      Task.async(fn -> Client.request(root, "run", fields, &send(parent, {:frame, tag, &1})) end)
    end

    first = send_run.(:first)
    # The first request is queued, and runs, before the second is sent.
    assert_receive {:frame, :first, %{"queued" => 0}}, 60_000
    second = send_run.(:second)
    {:ok, _} = Task.await(first, 600_000)
    {:ok, _} = Task.await(second, 600_000)
    %{first: [%{"queued" => 0} | frames(:first)], second: frames(:second)}
  end

  defp frames(tag) do
    receive do
      {:frame, ^tag, frame} -> [frame | frames(tag)]
    after
      0 -> []
    end
  end

  # One change while watching: an inner-lane run of the changed clause. The watch runs in
  # this process (the Mix test shell answers the process that prints); the edit is made
  # by another once the watch has its first snapshot.
  defp watch(root, ctx) do
    path = Path.join(root, @core)

    editor =
      spawn(fn ->
        receive do
          :watching ->
            File.write!(path, String.replace(File.read!(path), "when n > 0", "when 0 < n"))
        end
      end)

    opts = [runs: 1, poll_ms: 50, debounce_ms: 50, notify: fn _ -> send(editor, :watching) end]
    {:ok, config} = RunTask.watch_config(ctx)
    :ok = RunTask.watch_loop(["--format", "agent"], Map.put(ctx, :watch_opts, opts), config)
    infos = drain(:info)
    FixtureProject.git!(root, ["checkout", "--", @core])
    infos
  end

  # An edit to the application config (read once, at worker boot) gets a fresh pool.
  defp config_change(root, server, ctx) do
    config = Path.join(root, "config/config.exs")
    File.mkdir_p!(Path.dirname(config))
    File.write!(config, "import Config\nconfig :plain_lib, edited: true\n")
    outcome = run(Mix.Tasks.Juggernaut, @argv, ctx)
    status = Server.status(server)
    File.rm_rf!(Path.dirname(config))
    {outcome, status}
  end

  # A server with a short idle timeout stops by itself after a run, and its pool with it.
  defp idle(ctx) do
    opts = ServerTask.server_opts([idle_timeout: 300, workers: 2], ctx)
    {:ok, server} = Server.start(opts)
    ref = Process.monitor(server)
    {code, _out, _err} = run(Mix.Tasks.Juggernaut, @argv, ctx)
    %{"pool" => pool} = Server.status(server)
    down = receive do: ({:DOWN, ^ref, :process, _pid, reason} -> reason)
    %{code: code, pool: pool, down: down, files: Server.files(ctx.root)}
  end

  test "an attached run gives the standalone run's output and exit code", context do
    {code, _out, []} = context.standalone
    assert {^code, _attached_out, []} = context.attached
    standalone = document(context.standalone)["summary"]
    attached = document(context.attached)["summary"]

    assert attached["counts"] == standalone["counts"]
    assert attached["verdict"] == standalone["verdict"] and code == standalone["exit_code"]
    assert attached["score"] == standalone["score"]

    assert Enum.map(document(context.attached)["survivors"], & &1["id"]) ==
             Enum.map(document(context.standalone)["survivors"], & &1["id"])
  end

  test "the pool boots once and serves the next run warm", context do
    assert context.after_first["pool"] == %{"workers" => 2}
    assert context.after_second["pool"] == %{"workers" => 2}
    assert context.after_second["jobs"] == 2

    first = document(context.attached)["summary"]["durations_ms"]["phases"]["pool_boot"]
    second = document(context.again)["summary"]["durations_ms"]["phases"]["pool_boot"]
    # Measured, not estimated: the warm run's pool_boot is the hot load of changed beams.
    assert is_integer(first) and is_integer(second) and second < first

    assert document(context.again)["summary"]["counts"] ==
             document(context.attached)["summary"]["counts"]
  end

  test "there is one server and one pool per checkout", context do
    assert {2, [], [error]} = context.second_server
    assert error =~ "a server is already running for this checkout on 127.0.0.1:"

    # A run that does not attach meets the server's lock.
    assert {3, [json], ["error: " <> message, "category: lock; a retry can help"]} =
             context.no_server

    assert Jason.decode!(json)["error"]["message"] == message
    assert message =~ "lock"
  end

  test "every request needs the token", context do
    assert context.bad_token == %{"error" => "invalid token", "exit" => 2}
  end

  test "refuse_env is checked on each client's variable names", context do
    # An attached job's stderr, the error line with it, goes to the test's progress.
    assert {2, [json], []} = context.refused
    assert Jason.decode!(json)["error"]["message"] =~ "ANTHROPIC_API_KEY"
    refute json =~ "sk-x"
  end

  test "check runs on the warm pool", context do
    {code, [json], _err} = context.check
    document = Jason.decode!(json)
    assert code == 1 and document["kind"] == "check"
    assert [%{"id" => id, "status" => "survived"}] = document["mutants"]
    assert id == context.survived
  end

  test "requests queue first in, first out, and the waiting client is told", context do
    %{first: first_frames, second: second_frames} = context.queue
    assert %{"exit" => _} = List.last(first_frames)
    assert %{"exit" => _} = List.last(second_frames)
    assert Enum.count(first_frames, &(&1 == %{"queued" => 0})) == 1
    assert Enum.count(second_frames, &(&1 == %{"queued" => 1})) == 1
    assert Enum.count(second_frames, &(&1 == %{"queued" => 0})) == 1
  end

  test "--watch runs the inner lane on a saved change", context do
    assert Enum.any?(context.watch, &(&1 =~ "Changed: #{@core}"))
    [json] = Enum.filter(context.watch, &String.starts_with?(&1, "{"))
    summary = Jason.decode!(json)["summary"]
    assert summary["lane"] == "inner" and summary["advisory"] == true
    assert summary["counts"]["mutants"] > 0
    assert context.after_watch["jobs"] == context.after_second["jobs"] + 4
  end

  test "a config/ edit boots a fresh pool, and the run still equals the standalone one",
       context do
    assert context.after_watch["pools"] == 1
    assert context.after_config["pools"] == 2
    assert context.after_config["jobs"] == context.after_watch["jobs"] + 1

    {code, _out, []} = context.standalone
    assert {^code, _configured_out, []} = context.configured

    assert document(context.configured)["summary"]["counts"] ==
             document(context.standalone)["summary"]["counts"]
  end

  test "the idle timeout stops the server and releases its pool", context do
    assert context.idle.code in [0, 1]
    assert context.idle.pool == %{"workers" => 2}
    assert context.idle.down == :normal
    {address, token} = context.idle.files
    refute File.exists?(address) or File.exists?(token)
  end
end
