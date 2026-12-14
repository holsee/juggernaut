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
        halt: fn status -> send(test, {:halt, status}) end
      ],
      extra
    )
  end

  defp stopped(signal, root, extra \\ []),
    do: capture_io(:stderr, fn -> Stop.stopped(signal, task(root), opts(extra)) end)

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
            :result
          end,
          opts()
        )

      assert result == :result
      assert_received {:untrap, :sigterm, {:id, :sigterm}}
      assert_received {:untrap, :sigquit, {:id, :sigquit}}
      refute_received {:halt, _status}
    end

    test "takes the traps away when the task raises", %{tmp_dir: dir} do
      assert_raise RuntimeError, fn ->
        Stop.guard("juggernaut", dir, fn -> raise "task" end, opts())
      end

      assert_received {:untrap, :sigterm, _id}
      assert_received {:untrap, :sigquit, _id}
    end

    test "a trapped signal ends the VM with that signal's status", %{tmp_dir: dir} do
      for {signal, status} <- [sigterm: 143, sigquit: 131] do
        Stop.guard("juggernaut", dir, fn -> :ok end, opts())
        assert_received {:trap, ^signal, fun}
        assert capture_io(:stderr, fun) =~ "(exit #{status})"
        assert_received {:halt, ^status}
      end
    end

    test "runs the task where signals cannot be trapped", %{tmp_dir: dir} do
      refuse = fn _signal, _fun -> {:error, :not_sup} end
      assert Stop.guard("juggernaut", dir, fn -> :result end, opts(trap: refuse)) == :result
      refute_received {:untrap, _signal, _id}
    end
  end

  describe "stopped/3" do
    test "says in one line which signal it was and that there is no verdict", %{tmp_dir: dir} do
      assert stopped(:sigterm, dir) ==
               "error: mix juggernaut was stopped by SIGTERM and gave no verdict (exit 143)\n"

      assert_received {:halt, 143}

      assert stopped(:sigquit, dir) ==
               "error: mix juggernaut was stopped by SIGQUIT and gave no verdict (exit 131)\n"

      assert_received {:halt, 131}
    end

    test "says that the server may still finish the run of a stopped client" do
      assert Stop.message("juggernaut.check", 143, true) ==
               "error: mix juggernaut.check was stopped by SIGTERM (exit 143); the server it " <>
                 "was attached to may still finish the run"
    end

    test "releases the checkout lock this VM holds before it halts", %{tmp_dir: dir} do
      path = locked(dir, System.pid())
      test = self()
      stopped(:sigterm, dir, halt: fn _status -> send(test, {:held, File.exists?(path)}) end)
      assert_received {:held, false}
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
      {:ok, deaf} = Task.start_link(fn -> Process.sleep(:infinity) end)
      stderr = Process.whereis(:standard_error)
      Process.unregister(:standard_error)
      Process.register(deaf, :standard_error)

      try do
        Stop.stopped(:sigterm, task(dir), opts(step_ms: 50))
      after
        Process.unregister(:standard_error)
        Process.register(stderr, :standard_error)
      end

      assert_received {:halt, 143}
      # The line hung; the lock was still released.
      refute File.exists?(path)
    end
  end
end
