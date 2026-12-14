defmodule Juggernaut.CLI.Stop do
  @moduledoc """
  What a task does when a signal stops it (design notes §3, "Exit codes"): it ends with
  128 + the signal, as a process the signal killed would, so 143 for SIGTERM (`docker
  stop`, a cancelled job, a service manager) and 131 for SIGQUIT.

  The VM's own handlers end it with status 0 on both, which here means "gate passed".
  `guard/4` traps the two signals while a task runs. The VM's handler still runs after a
  trap that returns, so `stopped/3` halts the VM itself, whatever its clean-up did. The
  clean-up is short, since `docker stop` allows ten seconds: one line on stderr, then the
  checkout lock if this VM holds it. Each step gets two seconds and is then left. The
  workers end with the VM: each one's input closes.

  The traps go only when the task returned 0. After any other code the VM is about to end
  with it, and a signal that came while an `at_exit` hook runs would turn it into 0.

  A run sent to a server (`Juggernaut.Server.Client.attach/3`) is the server's: only the
  client stops, so its line says what becomes of the run (`message/3`).

  Where signals cannot be trapped (Windows) nothing is trapped and the task runs as it
  would without this. A stop before the task starts, while Mix still compiles the project,
  is out of its reach.
  """

  alias Juggernaut.Pool.Signal
  alias Juggernaut.Server.Client
  alias Juggernaut.Store
  alias Juggernaut.Store.Lock

  @statuses [sigterm: 143, sigquit: 131]

  @typedoc "The task to stop: its name, its checkout and the process that runs it."
  @type task :: %{name: String.t(), root: Path.t(), pid: pid()}

  @typedoc """
  How a signal is trapped and the VM halted; tests give their own, as they must trap no
  signal of the VM they run in. `:halt` is a module, a function and the arguments that
  follow the status; `:step_ms` is the time each clean-up step gets.
  """
  @type options :: [
          trap: (atom(), (-> term()) -> {:ok, term()} | {:error, term()}),
          untrap: (atom(), term() -> term()),
          halt: {module(), atom(), [term()]},
          step_ms: pos_integer()
        ]

  @doc """
  The options a task runs with. The halt does not wait for output still queued (`flush:
  false`), which a reader that has stopped reading would hold up for ever.
  """
  @spec defaults() :: options()
  def defaults do
    [
      trap: &System.trap_signal/2,
      untrap: &System.untrap_signal/2,
      halt: {:erlang, :halt, [[flush: false]]},
      step_ms: 2_000
    ]
  end

  @doc """
  Runs `fun`, the task `name` in the checkout at `root`, with the signals trapped, and
  returns its exit code. The traps go when that is 0, and stay for the end of the VM when
  it is another or `fun` raises. `opts` override `defaults/0`.
  """
  @spec guard(String.t(), Path.t(), (-> code), options()) :: code when code: non_neg_integer()
  def guard(name, root, fun, opts \\ []) do
    opts = Keyword.merge(defaults(), opts)
    task = %{name: name, root: root, pid: self()}

    trapped =
      for {signal, _status} <- @statuses,
          {:ok, id} <- [opts[:trap].(signal, fn -> stopped(signal, task, opts) end)],
          do: {signal, id}

    code = fun.()
    if code == 0, do: Enum.each(trapped, fn {signal, id} -> opts[:untrap].(signal, id) end)
    code
  end

  @doc "Ends the VM because `signal` stopped `task`: the clean-up, then the halt."
  @spec stopped(:sigterm | :sigquit, task(), options()) :: term()
  def stopped(signal, task, opts) do
    status = Keyword.fetch!(@statuses, signal)
    say = fn -> IO.puts(:stderr, message(task.name, status, Client.stage(task.pid))) end

    try do
      step(say, opts[:step_ms])
      step(fn -> Lock.release_own(Store.root(task.root)) end, opts[:step_ms])
    after
      {module, fun, args} = opts[:halt]
      apply(module, fun, [status | args])
    end
  end

  @doc """
  The stderr line of the task `name` stopped by the signal that `status` stands for, with
  its run at `stage` on a server (`Juggernaut.Server.Client.stage/1`). It does not say that
  there was no verdict: one may already be on stdout.
  """
  @spec message(String.t(), pos_integer(), Client.stage()) :: String.t()
  def message(name, status, stage) do
    "error: mix #{name} was stopped by #{Signal.of({:exit_status, status})} " <>
      case stage do
        nil -> "(exit #{status}, which is never a verdict)"
        :waiting -> "(exit #{status}) while it waited for the server: its run did not start"
        :running -> "(exit #{status}); the server it was attached to may still finish the run"
      end
  end

  # In a process of its own, so one that raises or hangs does not keep the VM from halting.
  defp step(fun, step_ms) do
    {pid, ref} = spawn_monitor(fun)

    receive do
      {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
    after
      step_ms -> Process.exit(pid, :kill)
    end
  end
end
