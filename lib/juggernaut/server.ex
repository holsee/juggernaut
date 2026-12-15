defmodule Juggernaut.Server do
  @moduledoc """
  The warm daemon of one checkout (`mix juggernaut.server`, design notes §12): one pool of
  workers kept between runs, a FIFO queue of jobs, and a socket clients attach to.

  It holds the checkout lock for as long as it runs, so a run that does not attach (for
  example `--no-server`) is refused with exit 3 naming the server, and there are never two
  pools. It listens on `127.0.0.1` on a port the system picks; `server/server.json` names
  the port and `server/token` (mode 0600) holds the token every request must carry.

  A `run` or `check` request is a job: the job runs the task (`mix juggernaut` or
  `mix juggernaut.check`) in a process of its own with the client's argv, exactly as the
  task runs standalone, with its output sent to the client (`Juggernaut.Server.Shell`).
  Each job loads `.juggernaut.exs` again, and the `refuse_env` check runs on the client's
  variable names before the job is queued. The pool boots with the first job (its compile
  builds the sandbox the workers load) and is reused while the config fingerprint, the
  pool size, `mix.exs`, `config/`, the test files and the sandbox build key (files under
  `priv/`, git-ignored ones included, the data files and named documents, in-repo path
  dependencies and `cache_env` values) stay the same (`pool_key/1`); otherwise it is
  stopped and a new one boots. A stopped acceptor stops the server. Workers load the beams
  a run's compile changed before its jobs (`Juggernaut.Pool.Worker.reload/1`), but a
  worker boots again instead when a changed module ran as it started, was loaded from
  memory (`Mimic.copy/1`), or is one a test file was compiled against (a macro, a struct, a
  doctested module, docs included), when a module of the project was added or deleted, and
  when a file a test file read as it compiled changed (a document it doctests, an
  `@external_resource`), so a warm run measures what a fresh one would, but for known gaps,
  which include a module moved to another file with its code unchanged, an edit to a
  persisted attribute (one read through `__info__(:attributes)`), project code that
  `config/runtime.exs` calls, and a document a `doctest_file` wildcard newly matches. An edit that adds or removes a
  mutant renumbers the mutants of the later files of the run: their workers boot again when
  one of them ran as they started or a test file was compiled against it, and the recycle
  says `renumbered`.

  A run on the pool booted for its request writes the cache as a cold run does. A run on a
  pool reused from an earlier request never writes the cache (in the gate or inner lane it
  reads it; the release lane and `--no-cache` read nothing), nor the coverage index: its `cache_written` says `a warm run does not write the cache`, in any lane. Its
  verdict is for the edit loop: before a verdict run stop the server, or take the verdict
  from CI.

  Options of `start_link/1`: `:root` (required), `:env` (`System.get_env/0`),
  `:idle_timeout_ms` (default 30 minutes; 0 never), `:workers` (pool size; default from
  the config), `:deps_path`, `:worker_opts` (extra worker options, for tests),
  `:force_unlock` (remove the checkout lock first, whoever holds it), `:tasks` (the task
  module of each request kind, `run` and `check`; the server's own tests give a fake one,
  HOL-149). A lock taken over from a holder that is gone is named by `status/1` under
  `"takeover"`, and a coverage index in a store moved aside as the server started
  (`Juggernaut.Store.Layout.moved_index/1`) under `"index_moved_aside"` (HOL-320). The jobs
  get that index in their context (`:index_moved_aside`), with `:index_told` to call once a
  run has warned of it, until one has: a job that ends before its run warns (a usage error,
  a config error, a crash) leaves it to the next. A job that dies abnormally leaves the
  marks of its run ended (`Juggernaut.Store.Unfinished.ended/2`): the server runs one job at
  a time, so nothing under its lock is still going on.
  """

  use GenServer

  alias Juggernaut.CLI
  alias Juggernaut.Config
  alias Juggernaut.Engine
  alias Juggernaut.Error
  alias Juggernaut.FileGuard
  alias Juggernaut.Pool
  alias Juggernaut.Sandbox
  alias Juggernaut.Server.Protocol
  alias Juggernaut.Server.Queue
  alias Juggernaut.Server.Shell
  alias Juggernaut.Store
  alias Juggernaut.Store.Layout
  alias Juggernaut.Store.Lock
  alias Juggernaut.Store.Unfinished

  @tasks %{"run" => Mix.Tasks.Juggernaut, "check" => Mix.Tasks.Juggernaut.Check}

  @doc "Starts the server (see the module doc)."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc "Starts the server unlinked (a task waits on it with a monitor)."
  @spec start(keyword()) :: GenServer.on_start()
  def start(opts), do: GenServer.start(__MODULE__, opts)

  @doc "The server's address and state: port, pool, queue and the running job."
  @spec status(GenServer.server()) :: map()
  def status(server), do: GenServer.call(server, :status)

  @doc """
  Stops the server: the pool, the lock and the address files go with it. A server that is
  already gone (its idle timeout, `--stop` from another shell) is `:ok` too.
  """
  @spec stop(GenServer.server()) :: :ok
  def stop(server) do
    GenServer.stop(server, :normal, :infinity)
  catch
    :exit, {reason, {GenServer, :stop, _args}} when reason in [:noproc, :normal] -> :ok
  end

  @doc "The files that name a running server: `{server.json, token}` under `root`'s store."
  @spec files(Path.t()) :: {Path.t(), Path.t()}
  def files(root) do
    dir = Layout.server_dir(Store.root(root))
    {Path.join(dir, "server.json"), Path.join(dir, "token")}
  end

  @impl GenServer
  def init(opts) do
    Process.flag(:trap_exit, true)
    root = Keyword.fetch!(opts, :root)
    store = Store.root(root)

    with {:ok, layout} <- Layout.ensure(store),
         {:ok, lock} <-
           Lock.acquire(store, "server-#{System.os_time(:millisecond)}",
             force: Keyword.get(opts, :force_unlock, false)
           ),
         {:ok, listen} <-
           :gen_tcp.listen(0, [ip: {127, 0, 0, 1}, reuseaddr: true] ++ Protocol.socket_opts()) do
      {:ok, port} = :inet.port(listen)
      token = 24 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)
      write_address(root, port, token)
      Shell.install()
      server = self()
      acceptor = spawn_link(fn -> accept(listen, server, token) end)
      Process.send_after(self(), :refresh, Lock.heartbeat_ms())

      state = %{
        root: root,
        env: Keyword.get_lazy(opts, :env, &System.get_env/0),
        opts: Map.new(opts),
        lock: lock,
        takeover: Lock.takeover_message(lock),
        index_moved_aside: Layout.moved_index(layout),
        index_untold: true,
        listen: listen,
        acceptor: acceptor,
        port: port,
        queue: Queue.new(),
        job: nil,
        pool: nil,
        idle: nil,
        jobs: 0,
        pools: 0
      }

      {:ok, arm_idle(state)}
    else
      {:error, %Error{} = error} ->
        {:stop, error}

      {:error, reason} ->
        {:stop,
         Error.infrastructure("cannot listen: #{inspect(reason)}", %{
           category: "server",
           retry: true
         })}
    end
  end

  defp write_address(root, port, token) do
    {address, token_file} = files(root)
    store = Store.root(root)
    guard = [root: store, caller: "the server"]
    :ok = FileGuard.mkdir_p(Path.dirname(address), guard)
    :ok = FileGuard.chmod(Path.dirname(address), 0o700, guard)
    # The token is never on disk with wider permissions: the file is 0600 before it is written.
    :ok = Store.write_atomic(token_file, token, [mode: 0o600] ++ guard)

    document = %{"port" => port, "os_pid" => System.pid(), "version" => Juggernaut.version()}
    :ok = Store.write_atomic(address, Jason.encode!(document), guard)
  end

  # ---------------------------------------------------------------- connections

  # The acceptor is linked to the server: when it stops (the listen socket closed, or an
  # accept error other than a client giving up), the server stops too rather than holding
  # the lock deaf (`handle_info/2` on its exit).
  defp accept(listen, server, token) do
    case :gen_tcp.accept(listen) do
      {:ok, socket} ->
        hand_off(socket, server, token)
        accept(listen, server, token)

      {:error, :closed} ->
        :ok

      {:error, reason} when reason in [:econnaborted, :econnreset] ->
        accept(listen, server, token)

      {:error, reason} ->
        exit({:accept, reason})
    end
  end

  # A connection whose socket cannot be handed over is dropped; the next one is served.
  defp hand_off(socket, server, token) do
    pid = spawn(fn -> connection(server, token) end)

    case :gen_tcp.controlling_process(socket, pid) do
      :ok ->
        send(pid, {:socket, socket})

      {:error, _reason} ->
        Process.exit(pid, :kill)
        :gen_tcp.close(socket)
    end
  end

  defp connection(server, token) do
    receive do
      {:socket, socket} ->
        with {:ok, frame} <- :gen_tcp.recv(socket, 0, 10_000) do
          serve(socket, Protocol.decode_request(frame, token), server)
        end

        :gen_tcp.close(socket)
    end
  end

  defp serve(socket, {:error, message}, _server),
    do: reply(socket, %{"error" => message, "exit" => 2})

  defp serve(socket, {:ok, %{request: "status"}}, server),
    do: reply(socket, %{"status" => status(server)})

  defp serve(socket, {:ok, %{request: "stop"}}, server) do
    reply(socket, %{"stopping" => true})
    spawn(fn -> stop(server) end)
  end

  defp serve(socket, {:ok, request}, server) do
    ref = Process.monitor(server)
    GenServer.cast(server, {:enqueue, request, self()})
    relay(socket, ref)
  end

  # Frames for the client until the job's exit code, the server going away, or the client
  # hanging up: this process then ends, and the server drops the job if it still waits.
  defp relay(socket, ref) do
    _ = :inet.setopts(socket, active: :once)

    receive do
      {:tcp, ^socket, _unexpected} ->
        relay(socket, ref)

      {:tcp_closed, ^socket} ->
        :ok

      {:tcp_error, ^socket, _reason} ->
        :ok

      {:queued, position} ->
        reply(socket, %{"queued" => position})
        relay(socket, ref)

      {:out, device, text} ->
        reply(socket, %{"out" => Atom.to_string(device), "data" => text})
        relay(socket, ref)

      {:exit, code} ->
        reply(socket, %{"exit" => code})

      {:crashed, message} ->
        reply(socket, %{"error" => message, "exit" => 3})

      {:DOWN, ^ref, :process, _server, _reason} ->
        reply(socket, %{"error" => "the server stopped", "exit" => 3})
    end
  end

  defp reply(socket, frame), do: :gen_tcp.send(socket, Protocol.encode(frame))

  # ---------------------------------------------------------------- server

  @impl GenServer
  def handle_cast({:enqueue, request, client}, state) do
    case refused(state, request) do
      nil ->
        # A client that hangs up while its job waits is dropped from the queue (`:DOWN`).
        Process.monitor(client)
        {position, queue} = Queue.push(state.queue, %{client: client, request: request})
        tell_waiting(client, position)
        {:noreply, state |> Map.put(:queue, queue) |> cancel_idle() |> dispatch()}

      error ->
        report(client, error, task(state, request), request)
        {:noreply, state}
    end
  end

  @impl GenServer
  def handle_call(:status, _from, state) do
    status = %{
      "port" => state.port,
      "os_pid" => System.pid(),
      "pool" => pool_status(state.pool),
      "running" => state.job && Enum.join(state.job.request.argv, " "),
      "queued" => Queue.waiting(state.queue),
      "jobs" => state.jobs,
      "pools" => state.pools,
      "takeover" => state.takeover,
      "index_moved_aside" => state.index_moved_aside
    }

    {:reply, status, state}
  end

  def handle_call({:pool, request}, _from, state) do
    case pool(state, request) do
      {:ok, pool, booted, state} -> {:reply, {:ok, pool.pid, booted}, %{state | pool: pool}}
      {:error, error, state} -> {:reply, {:error, error}, state}
    end
  end

  @impl GenServer
  def handle_info({:DOWN, ref, :process, _pid, reason}, %{job: %{ref: ref} = job} = state) do
    # The mark first: a client that hears its job crashed may read the latest run next.
    unfinished(state, reason)
    crashed(job.client, reason)
    state = %{state | job: nil, queue: Queue.done(state.queue), jobs: state.jobs + 1}
    {:noreply, state |> dispatch() |> arm_idle()}
  end

  def handle_info(:index_told, state), do: {:noreply, %{state | index_untold: false}}

  # A client gone: its waiting job is dropped and those behind it move up. A running job
  # is not cancelled (it may be mid-way through the pool); its output goes nowhere.
  def handle_info({:DOWN, _ref, :process, client, _reason}, state) do
    queue = Queue.drop(state.queue, client)

    if Queue.waiting(queue) < Queue.waiting(state.queue), do: tell_positions(queue)
    {:noreply, %{state | queue: queue}}
  end

  def handle_info(:idle, state) do
    if Queue.idle?(state.queue), do: {:stop, :normal, state}, else: {:noreply, state}
  end

  def handle_info(:refresh, state), do: {:noreply, refresh(state)}

  def handle_info({:EXIT, pid, reason}, %{acceptor: pid} = state),
    do: {:stop, {:shutdown, {:acceptor, reason}}, state}

  def handle_info({:EXIT, pid, _reason}, state), do: {:noreply, forget_pool(state, pid)}
  def handle_info(_other, state), do: {:noreply, state}

  defp refresh(state) do
    Lock.refresh(state.lock)
    Process.send_after(self(), :refresh, Lock.heartbeat_ms())
    state
  end

  # A pool that exits (stopped, or its workers failing past the restart limit) is gone.
  defp forget_pool(%{pool: %{pid: pid}} = state, pid), do: %{state | pool: nil}
  defp forget_pool(state, _pid), do: state

  # A job killed by a linked process ran no catch of its own, so its mark still says it runs.
  defp unfinished(_state, :normal), do: :ok
  defp unfinished(state, _reason), do: Unfinished.ended(Store.root(state.root), state.lock.run_id)

  defp crashed(_client, :normal), do: :ok

  # The job had no chance to report it, so the client does.
  defp crashed(client, reason) do
    [first | _rest] = reason |> Exception.format_exit() |> String.split("\n")
    send(client, {:crashed, "the run crashed on the server: " <> first})
  end

  @impl GenServer
  def terminate(_reason, state) do
    stop_pool(state.pool)
    :gen_tcp.close(state.listen)
    {address, token} = files(state.root)
    File.rm(address)
    File.rm(token)
    Lock.release(state.lock)
    Shell.uninstall()
  end

  # ---------------------------------------------------------------- jobs

  defp dispatch(%{job: nil} = state) do
    case Queue.next(state.queue) do
      {job, queue} ->
        tell_positions(queue)
        send(job.client, {:queued, 0})
        server = self()
        {pid, ref} = spawn_monitor(fn -> run_job(job, state, server) end)
        %{state | queue: queue, job: Map.merge(job, %{pid: pid, ref: ref})}

      :none ->
        state
    end
  end

  defp dispatch(state), do: state

  # Each client hears `{"queued": n}` when it joins behind others, when the queue moves,
  # and `{"queued": 0}` once, when its job starts (`dispatch/1`).
  defp tell_waiting(_client, 0), do: :ok
  defp tell_waiting(client, position), do: send(client, {:queued, position})

  defp tell_positions(queue) do
    Enum.each(Queue.positions(queue), fn {waiting, n} -> send(waiting.client, {:queued, n}) end)
  end

  defp run_job(%{client: client, request: request}, state, server) do
    Shell.sink(client)

    ctx = %{
      env: Map.merge(state.env, request.env),
      root: state.root,
      # juggernaut:ignore[atom] CLI.run/3 puts the same argv into a context that has none
      argv: request.argv,
      ansi: false,
      tty: false,
      progress: fn line -> send(client, {:out, :stderr, line <> "\n"}) end,
      pool: fn engine_request -> GenServer.call(server, {:pool, engine_request}, :infinity) end
    }

    ctx = Map.merge(ctx, Map.take(state.opts, [:deps_path, :worker_opts]))
    ctx = untold_index(ctx, state, server)
    code = CLI.run(task(state, request), request.argv, ctx)
    send(client, {:exit, code})
  end

  # A coverage index lost as the server started goes to its jobs until a run has told it.
  defp untold_index(ctx, %{index_untold: true, index_moved_aside: index}, server)
       when is_binary(index),
       do:
         Map.merge(ctx, %{
           index_moved_aside: index,
           index_told: fn -> send(server, :index_told) end
         })

  defp untold_index(ctx, _state, _server), do: ctx

  # The client's variable names against `refuse_env`, before the job is queued.
  defp refused(state, request) do
    names = Map.new(request.env_names, &{&1, "set"})

    with {:ok, config} <- Config.load(state.root, Map.merge(state.env, request.env)),
         :ok <- Config.check_env(config, names) do
      nil
    else
      {:error, error} -> error
    end
  end

  defp task(state, request),
    do: state.opts |> Map.get(:tasks, @tasks) |> Map.fetch!(request.request)

  defp report(client, error, task, request) do
    Shell.sink(client)
    code = CLI.refuse(task, request.argv, request.env, error)
    Shell.sink(nil)
    send(client, {:exit, code})
  end

  # ---------------------------------------------------------------- pool

  defp pool(state, request) do
    request = Map.put(request, :workers, state.opts[:workers])
    key = pool_key(request)

    case state.pool do
      %{key: ^key} = pool -> {:ok, pool, :reused, state}
      old -> start_pool(%{state | pool: stop_pool(old)}, request, key)
    end
  end

  defp start_pool(state, request, key) do
    # One peer's room in the connection budget is kept for the boot lane's worker.
    with {:ok, opts} <- Engine.pool_options(request, 1),
         {:ok, pid} <- Pool.start_link(opts) do
      {:ok, %{pid: pid, key: key, size: opts[:size]}, :fresh, %{state | pools: state.pools + 1}}
    else
      {:error, %Error{} = error} ->
        {:error, error, state}

      {:error, reason} ->
        {:error,
         Error.infrastructure("pool: #{inspect(reason)}", %{category: "pool", retry: true}),
         state}
    end
  end

  defp stop_pool(nil), do: nil

  defp stop_pool(%{pid: pid}) do
    if Process.alive?(pid), do: Supervisor.stop(pid, :shutdown)
    nil
  catch
    :exit, _gone -> nil
  end

  @doc """
  What a warm pool rests on: the config fingerprint (which covers `mix.lock`), the pool
  size, the files workers load once, at boot (paths and contents): `mix.exs`, every
  file under `config/` (the application config `loadconfig` and `app.config` read) and
  the test files, and the key the sandbox was last built under
  (`Juggernaut.Sandbox.build_key/1`): `priv/`, the other files under the test paths, the
  data files, the path dependencies in the repository and the `cache_env` values, which a
  worker's start may read too (HOL-610). The run's compile writes that key before it asks
  for the pool. A request with another key gets a new pool. The size is the server's
  `--workers`, else the config's: a run's own `--workers` does not resize a warm pool.
  """
  @spec pool_key(map()) :: term()
  def pool_key(request) do
    {request.config.fingerprint, request[:workers], boot_hash(request.root, request.config),
     Sandbox.build_key(Sandbox.dir(request.root))}
  end

  defp boot_hash(root, config) do
    tests = Enum.map(Engine.test_paths(config), &Path.join([root, &1, "**", "*.{ex,exs}"]))
    globs = [Path.join(root, "mix.exs"), Path.join([root, "config", "**", "*"]) | tests]

    globs
    |> Enum.flat_map(&Path.wildcard(&1, match_dot: true))
    |> Enum.filter(&File.regular?/1)
    |> Enum.sort()
    |> Enum.reduce(:crypto.hash_init(:sha256), fn path, acc ->
      :crypto.hash_update(acc, [path, 0, File.read!(path)])
    end)
    |> :crypto.hash_final()
  end

  defp pool_status(nil), do: nil
  defp pool_status(pool), do: %{"workers" => pool.size}

  # ---------------------------------------------------------------- idle

  defp arm_idle(state) do
    state = cancel_idle(state)

    case Map.get(state.opts, :idle_timeout_ms, 1_800_000) do
      0 -> state
      ms -> %{state | idle: Process.send_after(self(), :idle, ms)}
    end
  end

  defp cancel_idle(%{idle: nil} = state), do: state

  defp cancel_idle(state) do
    Process.cancel_timer(state.idle)
    %{state | idle: nil}
  end
end
