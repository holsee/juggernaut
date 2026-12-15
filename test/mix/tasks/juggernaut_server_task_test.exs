defmodule Mix.Tasks.JuggernautServerTaskTest do
  @moduledoc """
  `mix juggernaut.server` and `mix juggernaut --watch` without a pool: a server started
  on an empty project answers, survives stray messages, and stops cleanly; the watch
  starts a server, or attaches to a running one, and leaves one it did not start running.
  The runs on a warm pool are in `test/juggernaut/server_test.exs`.
  """
  # Mix.shell/1 is global, so these tests run serially.
  use Juggernaut.UnitCase, async: false

  alias Juggernaut.CLI
  alias Juggernaut.Error
  alias Juggernaut.Server
  alias Juggernaut.Server.Client
  alias Juggernaut.Server.Protocol
  alias Juggernaut.Server.Queue
  alias Juggernaut.Store
  alias Juggernaut.Store.Layout
  alias Juggernaut.Store.Lock
  alias Juggernaut.TestPaths
  alias Juggernaut.View
  alias Mix.Tasks.Juggernaut, as: RunTask
  alias Mix.Tasks.Juggernaut.Server, as: ServerTask

  @moduletag :tmp

  setup {Juggernaut.TestProcesses, :reap_on_exit}

  setup %{tmp_dir: dir} do
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(Mix.Shell.IO) end)
    File.mkdir_p!(Path.join(dir, "lib"))
    %{ctx: %{env: %{}, root: dir, progress: fn _line -> :ok end}}
  end

  defp infos do
    receive do
      {:mix_shell, :info, [message]} -> [message | infos()]
    after
      0 -> []
    end
  end

  test "a server answers, ignores stray messages and removes its files when stopped",
       %{ctx: ctx} do
    {:ok, server} = Server.start(ServerTask.server_opts([idle_timeout: 0], ctx))
    send(server, :stray)
    send(server, {:EXIT, self(), :normal})

    assert %{"pool" => nil, "queued" => 0, "jobs" => 0, "running" => nil} = Server.status(server)
    assert {:ok, %{"status" => %{"port" => port}}} = Client.request(ctx.root, "status", %{})
    assert is_integer(port)

    {address, token} = Server.files(ctx.root)
    assert File.exists?(address) and File.exists?(token)

    # Monitored first: the server may be gone by the time --stop returns.
    ref = Process.monitor(server)
    assert CLI.run(ServerTask, ["--stop"], ctx) == 0
    assert infos() == ["Stopping the server."]
    assert_receive {:DOWN, ^ref, :process, _pid, :normal}, 5_000
    refute File.exists?(address) or File.exists?(token)
    assert Client.address(ctx.root) == :none
  end

  test "an idle server stops by itself", %{ctx: ctx} do
    {:ok, server} = Server.start(ServerTask.server_opts([idle_timeout: 50], ctx))
    ref = Process.monitor(server)
    assert ServerTask.await(ref) == :ok
  end

  test "await reports a server that stopped abnormally" do
    ref = make_ref()
    send(self(), {:DOWN, ref, :process, self(), :killed})

    assert {:error, %{type: :infrastructure, message: "the server stopped: :killed"}} =
             ServerTask.await(ref)
  end

  test "mix juggernaut.server --watch serves while the watch runs, then stops", %{ctx: ctx} do
    ctx = Map.put(ctx, :watch_opts, runs: 0)
    assert CLI.run(ServerTask, ["--watch", "--idle-timeout", "0"], ctx) == 0
    assert [started, watching] = infos()

    assert started =~
             ~r/^Juggernaut server on 127\.0\.0\.1:\d+; the pool boots with the first run\.$/

    assert watching =~ "Watching lib, test, config: mix juggernaut --lane inner"
    assert Client.address(ctx.root) == :none
  end

  test "--watch starts a server and stops it after, or leaves a running one", %{ctx: ctx} do
    ctx = Map.put(ctx, :watch_opts, runs: 0)
    assert CLI.run(Mix.Tasks.Juggernaut, ["--watch"], ctx) == 0
    assert [watching] = infos()
    assert watching =~ "mix juggernaut --lane inner on each saved change"
    assert Client.address(ctx.root) == :none

    {:ok, server} = Server.start(ServerTask.server_opts([idle_timeout: 0], ctx))
    assert CLI.run(Mix.Tasks.Juggernaut, ["--watch", "--format", "agent"], ctx) == 0
    assert [watching] = infos()
    assert watching =~ "mix juggernaut --lane inner --format agent"
    assert %{"jobs" => 0} = Server.status(server)
    Server.stop(server)
  end

  test "mix juggernaut.server --watch with a bad config is a usage error, no server started",
       %{ctx: ctx} do
    File.write!(Path.join(ctx.root, ".juggernaut.exs"), "[workers: :lots]")
    ctx = Map.put(ctx, :watch_opts, runs: 0)
    assert CLI.run(ServerTask, ["--watch", "--idle-timeout", "0"], ctx) == 2
    assert infos() == []
    assert Client.address(ctx.root) == :none
    # The checkout lock was never taken: a server starts at once.
    assert {:ok, server} = Server.start(ServerTask.server_opts([idle_timeout: 0], ctx))
    Server.stop(server)
  end

  test "a server whose acceptor stops stops too, releasing the checkout", %{ctx: ctx} do
    {:ok, server} = Server.start(ServerTask.server_opts([idle_timeout: 0], ctx))
    ref = Process.monitor(server)
    %{acceptor: acceptor} = :sys.get_state(server)
    Process.exit(acceptor, {:accept, :emfile})

    assert_receive {:DOWN, ^ref, :process, _pid, {:shutdown, {:acceptor, {:accept, :emfile}}}},
                   5_000

    assert Client.address(ctx.root) == :none
    assert {:ok, again} = Server.start(ServerTask.server_opts([idle_timeout: 0], ctx))
    Server.stop(again)
  end

  test "the pool key follows mix.exs, config/, the test files and the sandbox build key", %{
    ctx: ctx
  } do
    File.write!(Path.join(ctx.root, "mix.exs"), "# project\n")
    File.mkdir_p!(Path.join(ctx.root, "test"))
    File.write!(Path.join(ctx.root, "test/a_test.exs"), "# a\n")
    {:ok, config} = Juggernaut.Config.load(ctx.root, %{})
    key = fn -> Server.pool_key(%{root: ctx.root, config: config, workers: 2}) end
    first = key.()
    assert key.() == first

    File.mkdir_p!(Path.join(ctx.root, "config"))
    File.write!(Path.join(ctx.root, "config/test.exs"), "import Config\n")
    with_config = key.()
    refute with_config == first

    File.write!(Path.join(ctx.root, "config/test.exs"), "import Config\nconfig :x, y: 1\n")
    edited = key.()
    refute edited == with_config

    File.write!(Path.join(ctx.root, "mix.exs"), "# project, edited\n")
    mix_edited = key.()
    refute mix_edited == edited

    File.write!(Path.join(ctx.root, "test/a_test.exs"), "# a, edited\n")
    test_edited = key.()
    refute test_edited == mix_edited

    File.mkdir_p!(Path.join(ctx.root, "test/deep/er"))
    File.write!(Path.join(ctx.root, "test/deep/er/b_test.exs"), "# b\n")
    deep_test = key.()
    refute deep_test == test_edited

    File.mkdir_p!(Path.join(ctx.root, "config/deep"))
    File.write!(Path.join(ctx.root, "config/deep/.hidden"), "a secret's name\n")
    hidden = key.()
    refute hidden == deep_test

    # HOL-610: the sandbox build key holds what else the start may read (priv/, test
    # data, data files, path dependencies in the repository, cache_env), and this run's
    # compile writes it before the pool is asked for.
    Juggernaut.Sandbox.put_build_key(Juggernaut.Sandbox.dir(ctx.root), "k1")
    built = key.()
    refute built == hidden
    Juggernaut.Sandbox.put_build_key(Juggernaut.Sandbox.dir(ctx.root), "k2")
    refute key.() == built
    refute Server.pool_key(%{root: ctx.root, config: config, workers: 3}) == key.()
  end

  test "a second server for the checkout is a usage error naming the first", %{ctx: ctx} do
    {:ok, server} = Server.start(ServerTask.server_opts([idle_timeout: 0], ctx))
    assert CLI.run(ServerTask, [], ctx) == 2
    assert CLI.run(ServerTask, ["--status"], ctx) == 0
    assert [status] = infos()

    assert status =~
             "pool not booted yet (it boots with the first run), idle, 0 queued, 0 jobs done"

    Server.stop(server)
  end

  test "mix juggernaut.server --watch outlives its idle timeout and stops once", %{ctx: ctx} do
    parent = self()

    # The watch waits well past the idle timeout before it takes its first look.
    notify = fn _snapshot ->
      wait = make_ref()
      Process.send_after(self(), wait, 300)
      assert_receive ^wait, 5_000
      send(parent, {:alive, Client.request(ctx.root, "status", %{})})
    end

    ctx = Map.put(ctx, :watch_opts, runs: 0, notify: notify)
    assert CLI.run(ServerTask, ["--watch", "--idle-timeout", "100ms"], ctx) == 0
    assert_received {:alive, {:ok, %{"status" => %{"jobs" => 0}}}}
    assert Client.address(ctx.root) == :none
  end

  test "a watch with no server to run a change says so", %{ctx: ctx} do
    notify = fn _snapshot -> File.write!(Path.join(ctx.root, "lib/a.ex"), "# a\n") end
    opts = [runs: 1, poll_ms: 20, debounce_ms: 20, notify: notify]
    {:ok, config} = RunTask.watch_config(ctx)

    assert RunTask.watch_loop([], Map.put(ctx, :watch_opts, opts), config) == :ok
    assert [_watching, "Changed: lib/a.ex"] = infos()
    assert_received {:mix_shell, :error, ["error: no server answered for this checkout" <> _]}
  end

  test "stopping a server that is already gone is :ok", %{ctx: ctx} do
    {:ok, server} = Server.start(ServerTask.server_opts([idle_timeout: 0], ctx))
    ref = Process.monitor(server)
    assert Server.stop(server) == :ok
    assert_receive {:DOWN, ^ref, :process, _pid, :normal}
    assert Server.stop(server) == :ok
  end

  test "the token is written owner-only, in an owner-only directory" do
    root = TestPaths.unique_tmp("server-token")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)

    {:ok, server} =
      Server.start(ServerTask.server_opts([idle_timeout: 0], %{env: %{}, root: root}))

    {_address, token} = Server.files(root)

    assert Bitwise.band(File.stat!(token).mode, 0o777) == 0o600
    assert Bitwise.band(File.stat!(Path.dirname(token)).mode, 0o777) == 0o700
    assert File.ls!(Path.dirname(token)) |> Enum.sort() == ["server.json", "token"]
    Server.stop(server)
  end

  test "a server listens on this machine alone, with a token of 24 random bytes", %{ctx: ctx} do
    {:ok, server} = Server.start(ServerTask.server_opts([idle_timeout: 0], ctx))
    %{listen: listen, port: port} = :sys.get_state(server)
    assert :inet.sockname(listen) == {:ok, {{127, 0, 0, 1}, port}}
    {_address, token} = Server.files(ctx.root)
    assert {:ok, bytes} = token |> File.read!() |> Base.url_decode64()
    assert byte_size(bytes) == 24
    Server.stop(server)
  end

  test "a server holds the checkout lock as one, and takes it only by force", %{ctx: ctx} do
    store = Store.root(ctx.root)
    {:ok, _layout} = Layout.ensure(store)
    {:ok, _lock} = Lock.acquire(store, "another-run")
    opts = ServerTask.server_opts([idle_timeout: 0], ctx)
    assert {:error, %Error{category: "lock"}} = Server.start(opts)

    {:ok, server} = Server.start([force_unlock: true] ++ opts)
    record = store |> Layout.lock_file() |> File.read!() |> Jason.decode!()
    assert "server-" <> ms = record["run_id"]
    assert_in_delta String.to_integer(ms), System.os_time(:millisecond), 60_000
    Server.stop(server)
  end

  test "a server linked to who starts it stops after half an hour without a job", %{ctx: ctx} do
    {:ok, server} = Server.start_link(root: ctx.root, env: %{})
    assert {:links, links} = Process.info(self(), :links)
    assert server in links
    assert Process.read_timer(:sys.get_state(server).idle) in 1_700_000..1_800_000
    Server.stop(server)
  end

  test "the status names the whole command line that runs", %{ctx: ctx} do
    {:ok, server} = Server.start(ServerTask.server_opts([idle_timeout: 0], ctx))
    busy(server, ["--lane", "inner"])
    assert %{"running" => "--lane inner"} = Server.status(server)
    Server.stop(server)
  end

  test "a client that hangs up while waiting leaves the queue, and those behind move up",
       %{ctx: ctx} do
    {:ok, server} = Server.start(ServerTask.server_opts([idle_timeout: 0], ctx))
    busy(server)
    first = waiting_client(ctx.root)
    assert frame(first) == %{"queued" => 1}
    second = waiting_client(ctx.root)
    assert frame(second) == %{"queued" => 2}
    assert %{"queued" => 2} = Server.status(server)

    :gen_tcp.close(first)
    assert frame(second) == %{"queued" => 1}
    assert %{"queued" => 1} = Server.status(server)

    :gen_tcp.close(second)
    Server.stop(server)
  end

  test "a job that starts at once is told its position once", %{ctx: ctx} do
    {:ok, server} = Server.start(ServerTask.server_opts([idle_timeout: 0], ctx))
    socket = waiting_client(ctx.root, "check", ["--format", "agent"])
    frames = all_frames(socket)

    assert [%{"queued" => 0} | rest] = frames
    refute %{"queued" => 0} in rest
    assert %{"exit" => _code} = List.last(frames)
    Server.stop(server)
  end

  # Makes the server believe a job runs, so the next requests wait behind it.
  defp busy(server, argv \\ ["busy"]) do
    :sys.replace_state(server, fn state ->
      job = %{client: self(), request: %{argv: argv}, ref: make_ref(), pid: self()}
      {_position, queue} = Queue.push(state.queue, job)
      {^job, queue} = Queue.next(queue)
      %{state | job: job, queue: queue}
    end)
  end

  defp waiting_client(root, kind \\ "run", argv \\ []) do
    {:ok, %{port: port, token: token}} = Client.address(root)
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, Protocol.socket_opts())
    fields = Map.put(Protocol.client_env(%{}), "argv", argv)
    :ok = :gen_tcp.send(socket, Protocol.request(kind, token, fields))
    socket
  end

  defp frame(socket) do
    {:ok, binary} = :gen_tcp.recv(socket, 0, 10_000)
    Jason.decode!(binary)
  end

  defp all_frames(socket) do
    case :gen_tcp.recv(socket, 0, 60_000) do
      {:ok, binary} -> [Jason.decode!(binary) | all_frames(socket)]
      {:error, :closed} -> []
    end
  end

  describe "the task's own work (HOL-152)" do
    test "server_opts/2 maps the flags and the context onto the server's options" do
      ctx = %{root: "/r", env: %{"A" => "1"}, deps_path: "/d", worker_opts: [x: 1], tty: true}

      assert ServerTask.server_opts([idle_timeout: 5, workers: 3, force_unlock: true], ctx) == [
               root: "/r",
               env: %{"A" => "1"},
               idle_timeout_ms: 5,
               workers: 3,
               force_unlock: true,
               deps_path: "/d",
               worker_opts: [x: 1]
             ]

      assert ServerTask.server_opts([], %{root: "/r", env: %{}}) == [
               root: "/r",
               env: %{},
               idle_timeout_ms: nil,
               workers: nil,
               force_unlock: false
             ]
    end

    test "a second server's refusal names the running one's address", %{ctx: ctx} do
      {:ok, server} = Server.start(ServerTask.server_opts([idle_timeout: 0], ctx))
      %{"port" => port, "os_pid" => os_pid} = Server.status(server)

      assert CLI.run(ServerTask, [], ctx) == 2

      assert_received {:mix_shell, :error,
                       ["error: a server is already running for this checkout on " <> address]}

      assert address == "127.0.0.1:#{port} (os pid #{os_pid})"
      Server.stop(server)
    end

    test "--status and --stop report a dropped connection as an error, exit 3",
         %{ctx: ctx} do
      for flag <- ["--status", "--stop"] do
        listen = dropping(ctx.root)
        assert CLI.run(ServerTask, [flag], ctx) == 3
        assert_received {:mix_shell, :error, ["error: lost the server connection: " <> _]}
        :gen_tcp.close(listen)
      end
    end

    test "without --watch the server serves until its idle timeout", %{ctx: ctx} do
      assert CLI.run(ServerTask, ["--idle-timeout", "50ms"], ctx) == 0
      assert ["Juggernaut server on 127.0.0.1:" <> _] = infos()
      assert Client.address(ctx.root) == :none
    end

    # HOL-320: a coverage index lost to a store moved aside is never silent.
    test "warns of a coverage index in a store it moved aside as it started", %{ctx: ctx} do
      store = Store.root(ctx.root)
      index = Layout.coverage_index_file(store)
      File.mkdir_p!(Path.dirname(index))
      File.write!(index, "not an index")

      assert CLI.run(ServerTask, ["--idle-timeout", "50ms"], ctx) == 0
      [old] = Path.wildcard(store <> "-old-*")
      moved = Layout.coverage_index_file(old)
      message = "warning: " <> View.index_moved_aside_line(moved)
      assert_received {:mix_shell, :error, [^message]}

      # The next server finds a store of this layout: no warning.
      assert CLI.run(ServerTask, ["--idle-timeout", "50ms"], ctx) == 0
      refute_received {:mix_shell, :error, [_message]}
    end

    # HOL-320 review: a watch that starts its own server warns as `mix juggernaut.server`
    # does, so a `--watch --dry-run`, whose runs never reach the engine, is not silent.
    test "--watch that starts its server warns of a coverage index it moved aside", %{ctx: ctx} do
      store = Store.root(ctx.root)
      File.mkdir_p!(Path.join(store, "coverage"))
      File.write!(Layout.coverage_index_file(store), "not an index")

      ctx = Map.put(ctx, :watch_opts, runs: 0)
      assert CLI.run(Mix.Tasks.Juggernaut, ["--watch", "--dry-run"], ctx) == 0
      [old] = Path.wildcard(store <> "-old-*")
      message = "warning: " <> View.index_moved_aside_line(Layout.coverage_index_file(old))
      assert_received {:mix_shell, :error, [^message]}
    end

    test "a server that stopped abnormally is a retryable server error" do
      ref = make_ref()
      send(self(), {:DOWN, ref, :process, self(), :killed})

      assert {:error, error} = ServerTask.await(ref)
      assert {error.category, error.retry, error.details} == {"server", true, %{}}
    end
  end

  # A server for `root` that takes one request, then drops the connection.
  defp dropping(root) do
    {:ok, listen} = :gen_tcp.listen(0, Protocol.socket_opts() ++ [ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listen)
    {address, token} = Server.files(root)
    File.mkdir_p!(Path.dirname(address))
    File.write!(address, Jason.encode!(%{port: port}))
    File.write!(token, "secret")

    spawn_link(fn ->
      {:ok, socket} = :gen_tcp.accept(listen)
      {:ok, _request} = :gen_tcp.recv(socket, 0)
      :ok = :gen_tcp.close(socket)
    end)

    listen
  end
end
