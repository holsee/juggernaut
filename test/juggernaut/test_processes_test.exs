defmodule Juggernaut.TestProcessesTest do
  @moduledoc """
  The clean-up of `Juggernaut.TestProcesses` against the leftovers it is for: a server
  that refuses to stop, and what a test that failed early left running.
  """
  # The reaper looks at every process of the VM.
  use Juggernaut.UnitCase, async: false

  alias Juggernaut.FakeServerTask
  alias Juggernaut.Server
  alias Juggernaut.Server.Client
  alias Juggernaut.Server.Protocol
  alias Juggernaut.TestProcesses

  @moduletag :tmp

  setup %{tmp_dir: root} do
    # A killed server leaves its Mix shell in place.
    shell = Mix.shell()
    on_exit(fn -> Mix.shell(shell) end)
    File.mkdir_p!(Path.join(root, "lib"))
    %{before: TestProcesses.snapshot()}
  end

  # A server started by a process that ends at once, as a test that fails early does.
  defp abandoned_server(root) do
    test = self()

    {_pid, ref} =
      spawn_monitor(fn ->
        {:ok, server} =
          Server.start(
            root: root,
            env: %{},
            idle_timeout_ms: 0,
            tasks: %{"run" => FakeServerTask}
          )

        send(test, {:server, server})
      end)

    assert_receive {:DOWN, ^ref, :process, _pid, :normal}, 5_000
    assert_received {:server, server}
    server
  end

  test "a server that refuses to stop is killed, with its acceptor and its port",
       %{tmp_dir: root, before: before} do
    server = abandoned_server(root)
    %{acceptor: acceptor, listen: listen} = :sys.get_state(server)
    # The server never comes back from this, so it handles no stop.
    hang = fn _state -> Process.sleep(:infinity) end
    send(server, {:system, {self(), make_ref()}, {:replace_state, hang}})

    assert TestProcesses.reap(before) == :ok
    refute Process.alive?(server) or Process.alive?(acceptor)
    assert :erlang.port_info(listen) == :undefined
  end

  test "a job left waiting is killed, also when its server is already gone",
       %{tmp_dir: root, before: before} do
    server = abandoned_server(root)
    {:ok, %{port: port, token: token}} = Client.address(root)
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, Protocol.socket_opts())
    fields = Map.put(Protocol.client_env(FakeServerTask.env()), "argv", ["wait"])
    :ok = :gen_tcp.send(socket, Protocol.request("run", token, fields))
    assert_receive {:job, job, ["wait"]}, 5_000
    Server.stop(server)
    assert Process.alive?(job)

    assert TestProcesses.reap(before) == :ok
    refute Process.alive?(job)
  end

  test "processes of before, and those they start since, are left alone", %{before: before} do
    old = start_supervised!({Agent, fn -> nil end})
    before = MapSet.put(before, old)
    young = Agent.get(old, fn _state -> spawn(fn -> Process.sleep(:infinity) end) end)
    on_exit(fn -> Process.exit(young, :kill) end)

    assert TestProcesses.reap(before) == :ok
    assert Process.alive?(old) and Process.alive?(young)
  end

  test "reap_on_exit/1 reaps once the test is over" do
    # Callbacks run last registered first, and a name keeps its place: the check runs after
    # the reaper.
    on_exit(:check, fn -> :ok end)
    assert TestProcesses.reap_on_exit(%{}) == :ok
    left = spawn(fn -> Process.sleep(:infinity) end)
    on_exit(:check, fn -> refute Process.alive?(left) end)
  end
end
