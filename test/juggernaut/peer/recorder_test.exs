defmodule Juggernaut.Peer.RecorderTest do
  # The recorder is one ETS table and a few :persistent_term keys for the whole VM.
  use Juggernaut.UnitCase, async: false

  # Drives the worker-side harness (switch, recorder, snapshot) that a mutation worker
  # runs on: left out of Juggernaut's own mutation runs (test_helper.exs).
  @moduletag :harness

  alias Juggernaut.Peer.Recorder
  alias Juggernaut.RecorderServer

  setup do
    on_exit(&Recorder.disarm/0)
    :ok
  end

  # A stand-in for the process that runs `ExUnit.run/1` in a job: it runs `fun` in a
  # child of its own, then reports the job's hits.
  defp job(fun, watch \\ []) do
    test = self()

    root =
      spawn(fn ->
        Recorder.start_job(self(), [])
        Recorder.watch(watch)
        {pid, ref} = spawn_monitor(fun)

        receive do
          {:DOWN, ^ref, :process, ^pid, _reason} -> send(test, {:hits, Recorder.finish_job()})
        end
      end)

    assert_receive {:hits, hits}, 5_000
    {root, hits}
  end

  # An unlinked server whose parent and ancestors are dead, as an app's singleton is to a
  # job: started by a process that has exited.
  defp orphan_server do
    test = self()
    {pid, ref} = spawn_monitor(fn -> send(test, {:server, RecorderServer.start()}) end)
    assert_receive {:server, {:ok, server}}
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
    on_exit(fn -> Process.exit(server, :kill) end)
    server
  end

  test "outside a job or boot nothing is recorded" do
    Recorder.arm()
    assert Recorder.hit(1) == :ok
    assert Recorder.finish_job() == []
  end

  test "a hit with no table is dropped, not raised" do
    Recorder.disarm()
    Recorder.start_job(self(), [])
    Recorder.disarm()
    assert Recorder.hit(3) == :ok
  end

  test "boot hits are sites, sorted and once each, and taking them empties the table" do
    Recorder.arm_boot()
    Enum.each([9, 2, 9, 4], &Recorder.hit/1)
    assert Recorder.take_boot() == [2, 4, 9]
    Recorder.hit(5)
    assert Recorder.take_boot() == []
  end

  test "the test's own process, and a Task it starts, owe their hits to the test" do
    Recorder.start_job(spawn(fn -> :ok end), [])
    Recorder.hit(1)
    Task.await(Task.async(fn -> Recorder.hit(2) end))

    me =
      {__MODULE__,
       :"test the test's own process, and a Task it starts, owe their hits to the test"}

    assert Recorder.finish_job() == [{1, {:test, me}}, {2, {:test, me}}]
  end

  test "a process the job's root started, and its children, owe their hits to the job" do
    {_root, hits} =
      job(fn ->
        Recorder.hit(1)
        {pid, ref} = spawn_monitor(fn -> Recorder.hit(2) end)
        assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
      end)

    assert hits == [{1, :job}, {2, :job}]
  end

  test "a GenServer serving a test's call owes the hit to the caller; " <>
         "a Task it starts is unattributed" do
    server = orphan_server()
    label = {:test, {__MODULE__, :"test #{test_name()}"}}
    test = self()

    {_root, hits} =
      job(
        fn ->
          Process.set_label({__MODULE__, :"test #{test_name()}"})
          GenServer.call(server, {:hit, 1})
          GenServer.call(server, {:task, 2})
          send(test, :called)
        end,
        [server]
      )

    assert_received :called
    assert [{1, ^label}, {2, {:none, {:process, _task}}}] = hits
  end

  defp test_name,
    do:
      "a GenServer serving a test's call owes the hit to the caller; a Task it starts is unattributed"

  test "a helper a watched server spawned is never owed to the server's last caller" do
    {agent, helper} = orphan_agent_with_helper()

    {_root, hits} =
      job(
        fn ->
          Process.set_label({__MODULE__, :"test x"})
          assert Agent.get(agent, & &1) == :state
          # The helper runs the site for a message, while the agent's last caller is x.
          send(helper, {:hit, 7, self()})
          assert_receive :hit
        end,
        [agent]
      )

    assert [{7, {:none, {:process, _helper}}}] = hits
  end

  # An Agent started by a process that has exited, with a helper it spawned at start.
  defp orphan_agent_with_helper do
    test = self()

    {pid, ref} =
      spawn_monitor(fn ->
        {:ok, agent} =
          Agent.start(fn ->
            send(test, {:helper, spawn(&helper/0)})
            :state
          end)

        send(test, {:agent, agent})
      end)

    assert_receive {:agent, agent}
    assert_receive {:helper, helper}
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
    on_exit(fn -> Process.exit(agent, :kill) end)
    {agent, helper}
  end

  defp helper do
    receive do
      {:hit, site, reply_to} ->
        Recorder.hit(site)
        send(reply_to, :hit)
    end
  end

  test "a singleton's casts, messages and calls from no test are unattributed, with the kind" do
    server = orphan_server()
    who = Recorder.name(server)
    test = self()

    {_root, hits} =
      job(
        fn ->
          GenServer.cast(server, {:hit, 1})
          send(server, {:hit, 2, self()})
          assert_receive {:hit, 2}
          send(test, :sent)
        end,
        [server]
      )

    assert_received :sent
    assert hits == [{1, {:none, {:cast, who}}}, {2, {:none, {:info, who}}}]

    # A call from a process whose spawner has exited: it reaches neither a test nor the job.
    {_root, hits} = job(fn -> orphan_call(server, 3) end, [server])
    assert hits == [{3, {:none, {:call, who}}}]
  end

  defp orphan_call(server, site) do
    me = self()

    middle =
      spawn(fn ->
        spawn(fn ->
          receive(do: (:go -> GenServer.call(server, {:hit, site})))
          send(me, :called)
        end)
        |> then(&send(me, {:caller, &1}))
      end)

    ref = Process.monitor(middle)
    assert_receive {:caller, caller}
    assert_receive {:DOWN, ^ref, :process, ^middle, :normal}
    send(caller, :go)
    assert_receive :called
  end

  test "a server without the debug function serves calls unattributed" do
    server = orphan_server()

    {_root, hits} =
      job(fn ->
        Process.set_label({__MODULE__, :"test one"})
        GenServer.cast(server, {:hit, 1})
        GenServer.call(server, {:hit, 2})
      end)

    who = Recorder.name(server)
    assert hits == [{1, {:none, {:process, who}}}, {2, {:none, {:process, who}}}]
  end

  test "a process acting for a test that has exited is unattributed from then on" do
    {_root, hits} =
      job(fn ->
        me = self()

        owner =
          spawn(fn ->
            Process.set_label({__MODULE__, :"test owner"})
            send(me, :labelled)
            receive(do: (:exit -> :ok))
          end)

        assert_receive :labelled

        worker =
          spawn(fn ->
            Process.put(:"$callers", [owner])
            Recorder.hit(1)
            send(me, :first)
            receive(do: (:again -> Recorder.hit(2)))
            send(me, :second)
          end)

        assert_receive :first
        ref = Process.monitor(owner)
        send(owner, :exit)
        assert_receive {:DOWN, ^ref, :process, ^owner, :normal}
        send(worker, :again)
        assert_receive :second
      end)

    # The worker's parent is the job's child, so with the owner gone it is the job's.
    assert hits == [{1, {:test, {__MODULE__, :"test owner"}}}, {2, :job}]
  end

  test "only an ExUnit test module's label names a test" do
    assert Recorder.test_label({__MODULE__, :"test x"}) == {__MODULE__, :"test x"}
    assert Recorder.test_label({:sql_sandbox_owner, %{started_by: self()}}) == nil
    assert Recorder.test_label({String, :upcase}) == nil
    assert Recorder.test_label(:undefined) == nil
  end

  test "the debug function keeps the served caller and the message kind" do
    caller = self()

    in_process = fn events ->
      task =
        Task.async(fn ->
          Enum.each(events, &(nil = Recorder.debug(nil, &1, :name)))
          {Process.get(:"$juggernaut_from"), Process.get(:"$juggernaut_in")}
        end)

      Task.await(task)
    end

    assert in_process.([{:in, {:"$gen_call", {caller, make_ref()}, :req}}]) == {caller, :call}
    assert in_process.([{:in, {{:call, {caller, make_ref()}}, :req}}]) == {caller, :call}
    assert in_process.([{:in, {:"$gen_cast", :req}}]) == {nil, :cast}
    assert in_process.([{:in, {:cast, :req}}]) == {nil, :cast}
    assert in_process.([{:in, :tick}]) == {nil, :info}
    assert in_process.([{:out, :reply, caller}]) == {nil, nil}
  end

  test "an app's tree gives its worker processes; an unknown app gives none" do
    assert Process.whereis(:telemetry_handler_table) in Recorder.app_processes(:telemetry)
    assert Recorder.app_processes(:no_such_app) == []
  end

  test "watch installs only on idle gen_servers and finish_job removes it" do
    server = orphan_server()
    task = Task.async(fn -> receive(do: (:stop -> :ok)) end)
    Recorder.start_job(self(), [])

    assert Recorder.watch([server, task.pid]) == [server]
    assert debug_installed?(server)

    Recorder.finish_job()
    refute debug_installed?(server)
    send(task.pid, :stop)
    Task.await(task)
  end

  defp debug_installed?(server) do
    {:status, _pid, _module, [_dictionary, _sys_state, _parent, debug | _misc]} =
      :sys.get_status(server)

    List.keymember?(debug, Recorder, 0)
  end

  test "a process is named by its registered name, else its initial call" do
    assert Recorder.name(Process.whereis(:telemetry_handler_table)) == ":telemetry_handler_table"
    assert Recorder.name(orphan_server()) == "Juggernaut.RecorderServer.init/1"
  end
end
