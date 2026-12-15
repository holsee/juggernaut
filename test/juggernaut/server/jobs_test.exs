defmodule Juggernaut.Server.JobsTest do
  @moduledoc """
  The server's jobs and pool on a fake task (`Juggernaut.FakeServerTask`) and fake VMs
  (`Juggernaut.FakeVm`), HOL-149: what each client hears, the queue, crashes, refusals,
  the warm pool and when it is replaced, the idle timeout and the lock. The runs of real
  tasks on a real pool are in `test/juggernaut/server_test.exs`.
  """
  # The server installs its Mix shell, which is global.
  use Juggernaut.UnitCase, async: false

  alias Juggernaut.FakeServerTask
  alias Juggernaut.FakeVm
  alias Juggernaut.Peer.Boot
  alias Juggernaut.Server
  alias Juggernaut.Server.Client
  alias Juggernaut.Server.Protocol
  alias Juggernaut.Store
  alias Juggernaut.Store.Layout
  alias Juggernaut.Store.Unfinished

  @moduletag :tmp

  @tasks %{"run" => FakeServerTask, "check" => FakeServerTask}

  defp vm_script do
    fn
      {:start, _peer_opts} -> :ok
      {Boot, :park, [_opts]} -> {:ok, %{}}
      {Boot, :resume, [_overrides]} -> {:ok, %{env: %{}, databases: []}}
    end
  end

  setup {Juggernaut.TestProcesses, :reap_on_exit}

  setup %{tmp_dir: root} do
    # The server is killed, not stopped, so it does not put the shell back itself.
    shell = Mix.shell()
    on_exit(fn -> Mix.shell(shell) end)
    File.mkdir_p!(Path.join(root, "lib"))
    %{root: root}
  end

  defp start(root, opts \\ []) do
    defaults = [
      root: root,
      env: %{"SERVER_SIDE" => "1"},
      idle_timeout_ms: 0,
      tasks: @tasks,
      worker_opts: [vm: {FakeVm, vm_script()}],
      workers: 2
    ]

    {:ok, server} = Server.start(Keyword.merge(defaults, opts))
    server
  end

  # Sends `argv` as a `kind` job and returns every frame the client hears.
  defp request(root, argv, kind \\ "run", env \\ %{}) do
    test = self()
    fields = Map.put(Protocol.client_env(Map.merge(FakeServerTask.env(test), env)), "argv", argv)
    result = Client.request(root, kind, fields, &send(test, {:frame, &1}))
    {result, frames()}
  end

  defp frames do
    receive do
      {:frame, frame} -> [frame | frames()]
    after
      0 -> []
    end
  end

  defp async_request(root, argv) do
    test = self()

    Task.async(fn ->
      fields = Map.put(Protocol.client_env(FakeServerTask.env(test)), "argv", argv)
      Client.request(root, "run", fields, &send(test, {:frame, argv, &1}))
    end)
  end

  test "a job's output and progress reach its client, then its exit code", %{root: root} do
    server = start(root)

    assert {{:ok, %{"exit" => 0}}, frames} = request(root, ["say", "hello", "working"])

    assert frames == [
             %{"queued" => 0},
             %{"out" => "stdout", "data" => "hello\n"},
             %{"out" => "stderr", "data" => "working\n"},
             %{"exit" => 0}
           ]

    assert {{:ok, %{"exit" => 1}}, _frames} = request(root, ["exit", "1"], "check")
    status = Server.status(server)
    assert %{"jobs" => 2, "running" => nil, "queued" => 0, "takeover" => nil} = status
    assert status["index_moved_aside"] == nil

    assert Map.keys(status) ==
             ~w(index_moved_aside jobs os_pid pool pools port queued running takeover)

    {address, _token} = Server.files(root)

    assert Jason.decode!(File.read!(address)) == %{
             "port" => status["port"],
             "os_pid" => System.pid(),
             "version" => Juggernaut.version()
           }
  end

  # HOL-320: a store the server moves aside as it starts loses its coverage index. The
  # server names it, and gives it to its jobs until one run has told it in its documents.
  test "names a coverage index in a store it moved aside, to its runs until one has told it", %{
    root: root
  } do
    store = Store.root(root)
    File.mkdir_p!(Path.join(store, "coverage"))
    File.write!(Layout.coverage_index_file(store), "not an index")
    server = start(root)

    assert [old] = Path.wildcard(store <> "-old-*")
    index = Layout.coverage_index_file(old)
    assert Server.status(server)["index_moved_aside"] == index

    request(root, ["ctx"], "check")
    assert_received {:ctx, %{index_moved_aside: ^index}}
    request(root, ["ctx"])
    assert_received {:ctx, %{index_moved_aside: ^index}}

    # A run that ended before its engine warned (HOL-320 review: a usage error in the job,
    # a config error before the pipeline, a crash) has told nothing.
    request(root, ["exit", "2"])
    request(root, ["crash"])
    request(root, ["ctx"])
    assert_received {:ctx, %{index_moved_aside: ^index}}

    request(root, ["tell"])
    request(root, ["ctx"])
    assert_received {:ctx, ctx}
    refute Map.has_key?(ctx, :index_moved_aside)
    assert Server.status(server)["index_moved_aside"] == index
  end

  # HOL-608 review: a job killed by a linked process runs no catch of its own; the server,
  # which runs one job at a time, ends its mark, or every read task says it still runs.
  test "a job killed by a linked process leaves a mark that says it was stopped", %{root: root} do
    start(root)
    store = Store.root(root)
    id = "20261124T090000Z-0b0b"
    assert {{:ok, %{"exit" => 3}}, _frames} = request(root, ["linked-crash", id])
    assert %{run_id: ^id, state: :stopped} = Unfinished.latest(store)
  end

  test "a job sees the client's variables over the server's, and the server's options",
       %{root: root} do
    start(root, deps_path: "/deps", env: %{"SERVER_SIDE" => "1", "JUGGERNAUT_X" => "server"})
    request(root, ["ctx"], "run", %{"JUGGERNAUT_X" => "client"})

    assert_received {:ctx, ctx}
    assert ctx.env["SERVER_SIDE"] == "1"
    assert ctx.env["JUGGERNAUT_X"] == "client"
    assert {ctx.root, ctx.argv, ctx.ansi, ctx.tty} == {root, ["ctx"], false, false}
    assert ctx.deps_path == "/deps"
    assert ctx.worker_opts == [vm: {FakeVm, vm_script()}]
  end

  test "a job that crashes ends its client with exit 3, and the next job runs", %{root: root} do
    server = start(root)

    assert {{:ok, %{"exit" => 3}}, _frames} = request(root, ["crash"])
    assert {{:ok, %{"exit" => 0}}, _frames} = request(root, ["exit", "0"])
    assert %{"jobs" => 2} = Server.status(server)
  end

  test "a crash whose reason has several lines is told in one", %{root: root} do
    start(root)
    task = async_request(root, ["wait"])
    assert_receive {:job, job, ["wait"]}, 5_000
    stacktrace = [{Juggernaut.CLI, :run, 3, [file: ~c"lib/juggernaut/cli.ex", line: 1]}]
    Process.exit(job, {%RuntimeError{message: "the cause"}, stacktrace})

    assert {:ok, %{"exit" => 3, "error" => "the run crashed on the server: " <> reason}} =
             Task.await(task)

    assert reason != ""
    refute reason =~ "\n"
  end

  test "jobs run one at a time, first in first out, each client told where it is",
       %{root: root} do
    server = start(root)
    first = async_request(root, ["wait"])
    assert_receive {:job, waiting, ["wait"]}, 5_000

    second = async_request(root, ["exit", "2"])
    assert_receive {:frame, ["exit", "2"], %{"queued" => 1}}, 5_000
    assert %{"running" => "wait", "queued" => 1} = Server.status(server)
    refute_received {:job, _pid, ["exit", "2"]}

    send(waiting, :go)
    assert {:ok, %{"exit" => 0}} = Task.await(first)
    assert {:ok, %{"exit" => 2}} = Task.await(second)
    assert_received {:frame, ["exit", "2"], %{"queued" => 0}}
    assert %{"jobs" => 2, "queued" => 0} = Server.status(server)
  end

  test "a client that hangs up mid-job leaves the job to finish", %{root: root} do
    server = start(root)
    {:ok, %{port: port, token: token}} = Client.address(root)
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, Protocol.socket_opts())
    fields = Map.put(Protocol.client_env(FakeServerTask.env()), "argv", ["wait"])
    :ok = :gen_tcp.send(socket, Protocol.request("run", token, fields))
    assert_receive {:job, job, ["wait"]}, 5_000

    :gen_tcp.close(socket)
    assert %{"running" => "wait"} = Server.status(server)
    ref = Process.monitor(job)
    send(job, :go)
    assert_receive {:DOWN, ^ref, :process, ^job, :normal}, 5_000
    assert {{:ok, %{"exit" => 0}}, _frames} = request(root, ["exit", "0"])
    assert %{"jobs" => 2} = Server.status(server)
  end

  test "a client whose server stops mid-job hears it, exit 3", %{root: root} do
    server = start(root)
    task = async_request(root, ["wait"])
    assert_receive {:job, job, ["wait"]}, 5_000

    Server.stop(server)
    assert {:ok, %{"error" => "the server stopped", "exit" => 3}} = Task.await(task)
    send(job, :go)
  end

  test "a request refused by refuse_env is reported in its format and never runs",
       %{root: root} do
    File.write!(Path.join(root, ".juggernaut.exs"), ~s([refuse_env: ["JG_SECRET"]]))
    start(root)

    assert {{:ok, %{"exit" => 2}}, frames} =
             request(root, ["--format", "agent"], "run", %{"JG_SECRET" => "x"})

    assert [%{"out" => "stdout", "data" => document} | rest] = frames
    assert %{"error" => %{"message" => message}} = Jason.decode!(document)
    assert message =~ "JG_SECRET"
    assert Enum.any?(rest, &match?(%{"out" => "stderr"}, &1))
    assert List.last(frames) == %{"exit" => 2}
    refute_received {:job, _pid, _args}

    # The server serves on.
    assert {{:ok, %{"exit" => 0}}, _frames} = request(root, ["exit", "0"])
  end

  test "a request with a bad token or of an unknown kind is refused, exit 2", %{root: root} do
    start(root)
    {:ok, %{port: port}} = Client.address(root)
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, Protocol.socket_opts())
    :ok = :gen_tcp.send(socket, Protocol.request("run", "not the token", %{}))
    {:ok, frame} = :gen_tcp.recv(socket, 0, 5_000)
    assert %{"error" => _message, "exit" => 2} = Jason.decode!(frame)
  end

  test "a stop request is answered, and the server stops", %{root: root} do
    server = start(root)
    ref = Process.monitor(server)

    assert {{:ok, %{"stopping" => true}}, _frames} = request(root, [], "stop")
    assert_receive {:DOWN, ^ref, :process, ^server, :normal}, 5_000
  end

  describe "the pool" do
    test "boots with the first job that asks, and is kept while its key holds",
         %{root: root} do
      server = start(root)
      request(root, ["pool"])
      # Booted for this job: its run writes the cache as a cold run does.
      assert_received {:pool, {:ok, pool, :fresh}}
      assert %{"pool" => %{"workers" => workers}, "pools" => 1} = Server.status(server)
      # The server's two, or fewer where this VM has fewer schedulers.
      assert workers in 1..2

      request(root, ["pool"])
      assert_received {:pool, {:ok, ^pool, :reused}}
      assert %{"pools" => 1} = Server.status(server)

      File.write!(Path.join(root, "mix.exs"), "# changed\n")
      ref = Process.monitor(pool)
      request(root, ["pool"])
      assert_received {:pool, {:ok, fresh, :fresh}}
      refute fresh == pool
      assert_receive {:DOWN, ^ref, :process, ^pool, _reason}, 5_000
      assert %{"pools" => 2} = Server.status(server)
    end

    test "the server's size is the pool's, within the config's", %{root: root} do
      one = start(root, workers: 1)
      request(root, ["pool"])
      assert_received {:pool, {:ok, _pool, :fresh}}
      assert %{"pool" => %{"workers" => 1}} = Server.status(one)
      Server.stop(one)

      server = start(root, workers: nil)
      request(root, ["pool"])
      assert_received {:pool, {:ok, _pool, :fresh}}
      assert %{"pool" => %{"workers" => workers}} = Server.status(server)
      assert workers > 0
    end

    # Killing the pool kills its workers, which log their going.
    @tag :capture_log
    test "a pool that exits is forgotten, and the next job boots another", %{root: root} do
      server = start(root)
      request(root, ["pool"])
      assert_received {:pool, {:ok, pool, :fresh}}

      Process.exit(pool, :kill)
      :ok = wait_for(fn -> Server.status(server)["pool"] == nil end)

      request(root, ["pool"])
      assert_received {:pool, {:ok, again, :fresh}}
      refute again == pool
    end

    test "a pool that cannot start is the job's error", %{root: root} do
      File.write!(
        Path.join(root, ".juggernaut.exs"),
        "[connections: [budget: 5, per_worker: 6]]"
      )

      first = start(root)
      request(root, ["pool"])
      assert_received {:pool, {:error, %Juggernaut.Error{type: :config}}}
      Server.stop(first)

      File.rm!(Path.join(root, ".juggernaut.exs"))
      server = start(root, worker_opts: [no_such_option: 1])
      request(root, ["pool"])
      assert_received {:pool, {:error, error}}
      assert error.message =~ "pool: "
      assert {error.category, error.retry} == {"pool", true}
      assert %{"pool" => nil} = Server.status(server)
    end

    test "is stopped with the server", %{root: root} do
      server = start(root)
      request(root, ["pool"])
      assert_received {:pool, {:ok, pool, :fresh}}
      ref = Process.monitor(pool)

      Server.stop(server)
      assert_receive {:DOWN, ^ref, :process, ^pool, _reason}, 5_000
    end
  end

  test "an idle timeout waits for the running job, then stops the server", %{root: root} do
    server = start(root, idle_timeout_ms: 100)
    ref = Process.monitor(server)
    task = async_request(root, ["wait"])
    assert_receive {:job, job, ["wait"]}, 5_000

    send(server, :idle)
    assert %{"running" => "wait"} = Server.status(server)

    send(job, :go)
    assert {:ok, %{"exit" => 0}} = Task.await(task)
    assert_receive {:DOWN, ^ref, :process, ^server, :normal}, 5_000
  end

  test "the lock is refreshed on each heartbeat and released at the end", %{root: root} do
    server = start(root)
    lock = root |> Store.root() |> Layout.lock_file()
    File.touch!(lock, 0)

    send(server, :refresh)
    _state = :sys.get_state(server)
    assert File.stat!(lock, time: :posix).mtime > 0

    Server.stop(server)
    refute File.exists?(lock)
  end

  test "a second server on a locked checkout does not start", %{root: root} do
    start(root)
    assert {:error, %Juggernaut.Error{}} = Server.start(root: root, idle_timeout_ms: 0)
  end

  # Polls `check` (each call a round trip to the server, so no time passes unseen).
  defp wait_for(check, tries \\ 500) do
    cond do
      check.() -> :ok
      tries == 0 -> :timeout
      true -> wait_for(check, tries - 1)
    end
  end
end
