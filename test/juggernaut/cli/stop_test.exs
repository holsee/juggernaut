defmodule Juggernaut.CLI.StopTest do
  @moduledoc """
  `Juggernaut.CLI.Stop` with a trap and a halt that only tell the test: no signal of the
  test VM (or of a worker of a self-run) is ever trapped here. The real ones run in a VM
  of their own in `stop_vm_test.exs`.
  """
  # One test captures stderr, which is global.
  use Juggernaut.UnitCase, async: false

  import ExUnit.CaptureIO

  alias Juggernaut.CLI.Stop
  alias Juggernaut.Store
  alias Juggernaut.Store.Layout
  alias Juggernaut.Store.Lock

  @moduletag :tmp

  defp opts(extra \\ []) do
    test = self()

    Keyword.merge(
      [
        trap: fn signal, fun ->
          send(test, {:trap, signal, fun})
          {:ok, {:id, signal}}
        end,
        untrap: fn signal, id -> send(test, {:untrap, signal, id}) end,
        halt: {__MODULE__, :halted, [test]},
        step_ms: 2_000
      ],
      extra
    )
  end

  def halted(status, test), do: send(test, {:halt, status})

  def held(status, test, path), do: send(test, {:held, status, File.exists?(path)})

  # `:ok` is the last step's: it ended by itself, in its time.
  defp stopped(signal, root, extra \\ []) do
    capture_io(:stderr, fn ->
      assert Stop.stopped(signal, task(root), opts(extra)) == :ok
    end)
  end

  defp task(root), do: %{name: "juggernaut", root: root, pid: self()}

  defp locked(root, os_pid) do
    store = Store.root(root)
    {:ok, _layout} = Layout.ensure(store)
    {:ok, lock} = Lock.acquire(store, "run-1", os_pid: os_pid)
    lock.path
  end

  describe "guard/4" do
    test "traps both signals while the task runs, and no longer", %{tmp_dir: dir} do
      result =
        Stop.guard(
          "juggernaut",
          dir,
          fn ->
            assert_received {:trap, :sigterm, _fun}
            assert_received {:trap, :sigquit, _fun}
            refute_received {:untrap, _signal, _id}
            0
          end,
          opts()
        )

      assert result == 0
      assert_received {:untrap, :sigterm, {:id, :sigterm}}
      assert_received {:untrap, :sigquit, {:id, :sigquit}}
      refute_received {:halt, _status}
    end

    # The VM is about to end with the task's code, and a signal while an `at_exit` hook
    # runs must not turn that into 0.
    test "keeps the traps after a task that failed or raised", %{tmp_dir: dir} do
      for code <- 1..3, do: assert(Stop.guard("juggernaut", dir, fn -> code end, opts()) == code)

      assert_raise RuntimeError, fn ->
        Stop.guard("juggernaut", dir, fn -> raise "task" end, opts())
      end

      refute_received {:untrap, _signal, _id}
    end

    test "a trapped signal releases the lock and ends the VM with its status", %{tmp_dir: dir} do
      for {signal, status} <- [sigterm: 143, sigquit: 131] do
        lock = locked(dir, System.pid())
        Stop.guard("juggernaut", dir, fn -> 0 end, opts())
        assert_received {:trap, ^signal, fun}
        assert capture_io(:stderr, fun) =~ "(exit #{status},"
        assert_received {:halt, ^status}
        refute File.exists?(lock)
      end
    end

    test "runs the task where signals cannot be trapped", %{tmp_dir: dir} do
      refuse = fn _signal, _fun -> {:error, :not_sup} end
      assert Stop.guard("juggernaut", dir, fn -> 0 end, opts(trap: refuse)) == 0
      refute_received {:untrap, _signal, _id}
    end
  end

  # The real trap and the real halt run only in the VMs of `stop_vm_test.exs`, which a
  # self-run leaves out.
  describe "defaults/0" do
    test "trap the VM's signals and halt it without waiting for queued output" do
      assert Stop.defaults() == [
               trap: &System.trap_signal/2,
               untrap: &System.untrap_signal/2,
               halt: {:erlang, :halt, [[flush: false]]},
               step_ms: 2_000
             ]
    end

    test "are what a task runs with", %{tmp_dir: dir} do
      # Only the trap is given: `untrap` and `halt` come from the defaults.
      refuse = fn signal, fun -> {:error, send(self(), {signal, fun})} end
      assert Stop.guard("juggernaut", dir, fn -> 0 end, trap: refuse) == 0
      assert_received {:sigterm, _fun}
      unknown = fn _signal, _fun -> {:ok, :no_such_trap} end
      assert Stop.guard("juggernaut", dir, fn -> 0 end, trap: unknown) == 0
    end
  end

  describe "message/3" do
    test "says what becomes of a run on a server" do
      stopped = "error: mix juggernaut.check was stopped by SIGTERM "

      assert Stop.message("juggernaut.check", 143, nil) ==
               stopped <> "(exit 143, which is never a verdict)"

      assert Stop.message("juggernaut.check", 143, :waiting) ==
               stopped <> "(exit 143) while it waited for the server: its run did not start"

      assert Stop.message("juggernaut.check", 143, :running) ==
               stopped <> "(exit 143); the server it was attached to may still finish the run"
    end
  end

  describe "stopped/3" do
    test "says in one line which signal it was", %{tmp_dir: dir} do
      assert stopped(:sigterm, dir) ==
               "error: mix juggernaut was stopped by SIGTERM (exit 143, which is never a verdict)\n"

      assert_received {:halt, 143}

      assert stopped(:sigquit, dir) ==
               "error: mix juggernaut was stopped by SIGQUIT (exit 131, which is never a verdict)\n"

      assert_received {:halt, 131}
    end

    test "releases the checkout lock this VM holds before it halts", %{tmp_dir: dir} do
      path = locked(dir, System.pid())
      stopped(:sigterm, dir, halt: {__MODULE__, :held, [self(), path]})
      assert_received {:held, 143, false}
    end

    test "leaves a lock another run holds, with this host name and pid", %{tmp_dir: dir} do
      path = locked(dir, System.pid())
      File.write!(path, path |> File.read!() |> String.replace("run-1", "run-2"))
      stopped(:sigterm, dir)
      assert File.exists?(path)
      assert_received {:halt, 143}
    end

    # A root that is no path makes the release raise.
    @tag :capture_log
    test "halts with the signal's status when the clean-up raises" do
      assert stopped(:sigterm, :no_path) =~ "SIGTERM"
      assert_received {:halt, 143}
    end

    test "halts with the signal's status when the clean-up hangs", %{tmp_dir: dir} do
      path = locked(dir, System.pid())

      # A stderr that never answers, as a full pipe nobody reads.
      test = self()

      {:ok, deaf} =
        Task.start_link(fn ->
          receive do
            {:io_request, writer, _ref, _request} ->
              ref = Process.monitor(writer)

              receive(
                do: ({:DOWN, ^ref, :process, _pid, reason} -> send(test, {:writer, reason}))
              )

              Process.sleep(:infinity)
          end
        end)

      stderr = Process.whereis(:standard_error)
      Process.unregister(:standard_error)
      Process.register(deaf, :standard_error)

      try do
        assert Stop.stopped(:sigterm, task(dir), opts(step_ms: 50)) == :ok
      after
        Process.unregister(:standard_error)
        Process.register(stderr, :standard_error)
      end

      assert_received {:halt, 143}
      # The line hung and was given up; the lock was still released.
      assert_receive {:writer, :killed}, 5_000
      refute File.exists?(path)
    end
  end
end
