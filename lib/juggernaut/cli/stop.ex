defmodule Juggernaut.CLI.Stop do
  @moduledoc """
  What a task does when a signal stops it (design notes §3, "Exit codes"): it ends with
  128 + the signal, as a process the signal killed would, so 143 for SIGTERM (`docker
  stop`, a cancelled job, a service manager) and 131 for SIGQUIT.

  The VM's own handlers end it with status 0 on both, which here means "gate passed".
  `guard/4` traps the two signals while a task runs. The VM's handler still runs after a
  trap that returns, so `stopped/3` halts the VM itself, whatever its clean-up did. The
  clean-up is short, since `docker stop` allows ten seconds: one line on stderr, then the
  checkout lock if this VM holds it. Each step gets two seconds and is then left. The halt
  does not wait for output still queued, which a reader that has stopped reading would
  hold up for ever. The workers end with the VM: each one's input closes.

  A run attached to a server (`Juggernaut.Server.Client.attach/3`) is the server's: only
  the client stops, so its line says that the run may still finish.

  Where signals cannot be trapped (Windows) nothing is trapped and the task runs as it
  would without this. A stop before the task starts, while Mix still compiles the project,
  is out of its reach.
  """

  alias Juggernaut.Pool.Signal
  alias Juggernaut.Server.Client
  alias Juggernaut.Store
  alias Juggernaut.Store.Lock

  @statuses [sigterm: 143, sigquit: 131]
  @step_ms 2_000

  @typedoc "The task to stop: its name, its checkout and the process that runs it."
  @type task :: %{name: String.t(), root: Path.t(), pid: pid()}

  @typedoc """
  How a signal is trapped and the VM halted, for tests, which must trap no signal of the
  VM they run in: `:trap` (`System.trap_signal/2`), `:untrap` (`System.untrap_signal/2`),
  `:halt` (given the status) and `:step_ms`, the time each clean-up step gets.
  """
  @type options :: [
          trap: (atom(), (-> term()) -> {:ok, term()} | {:error, term()}),
          untrap: (atom(), term() -> term()),
          halt: (pos_integer() -> term()),
          step_ms: pos_integer()
        ]

  @doc """
  Runs `fun`, the task `name` in the checkout at `root`, with the signals trapped, and
  returns what it returns. The traps go when it ends, however it ends.
  """
  @spec guard(String.t(), Path.t(), (-> result), options()) :: result when result: term()
  def guard(name, root, fun, opts \\ []) do
    trap = Keyword.get(opts, :trap, &System.trap_signal/2)
    untrap = Keyword.get(opts, :untrap, &System.untrap_signal/2)
    task = %{name: name, root: root, pid: self()}

    trapped =
      for {signal, _status} <- @statuses,
          {:ok, id} <- [trap.(signal, fn -> stopped(signal, task, opts) end)],
          do: {signal, id}

    try do
      fun.()
    after
      Enum.each(trapped, fn {signal, id} -> untrap.(signal, id) end)
    end
  end

  @doc "Ends the VM because `signal` stopped `task`: the clean-up, then the halt."
  @spec stopped(:sigterm | :sigquit, task(), options()) :: term()
  def stopped(signal, task, opts \\ []) do
    status = Keyword.fetch!(@statuses, signal)
    step_ms = Keyword.get(opts, :step_ms, @step_ms)

    try do
      step(
        fn -> IO.puts(:stderr, message(task.name, status, Client.attached?(task.pid))) end,
        step_ms
      )

      step(fn -> Lock.release_own(Store.root(task.root)) end, step_ms)
    after
      Keyword.get(opts, :halt, &halt/1).(status)
    end
  end

  @doc """
  The stderr line of the task `name` stopped by the signal that `status` stands for;
  `attached?` when its run is a server's, which the signal did not stop.
  """
  @spec message(String.t(), pos_integer(), boolean()) :: String.t()
  def message(name, status, attached?) do
    stopped = "error: mix #{name} was stopped by #{Signal.of({:exit_status, status})}"

    if attached?,
      do: "#{stopped} (exit #{status}); the server it was attached to may still finish the run",
      else: "#{stopped} and gave no verdict (exit #{status})"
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

  defp halt(status), do: :erlang.halt(status, flush: false)
end
