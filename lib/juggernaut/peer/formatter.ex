defmodule Juggernaut.Peer.Formatter do
  @moduledoc """
  The ExUnit formatter of a worker's jobs (design notes §10.5): it prints nothing and
  sends each finished test, as a small map, to the process that runs the job.

  ExUnit starts a formatter for every run with the run's configuration, where the job
  puts `juggernaut_collector` (the pid to send to) and `juggernaut_job` (a reference
  that tags every message, so a message of an earlier job is never taken for this one's).
  Messages:

    * `{:juggernaut_started, job, {module, name}}` for each test ExUnit starts;
    * `{:juggernaut_test, job, outcome}` for each finished test (see `outcome/1`). Once
      `max_failures` is reached, a test that finishes afterwards (in another async
      module, already running) is not reported finished, only started
      (`docs/dependencies/exunit.md`, "max_failures");
    * `{:juggernaut_max_failures, job}` when ExUnit stops at `max_failures`;
    * `{:juggernaut_suite_finished, job}` last.

  With `juggernaut_output` (a `Juggernaut.Peer.TestOutput` device) a failure also carries
  what the test wrote itself.

  With `juggernaut_running` (an ETS table of the job's) it also keeps there the tests and
  modules that have started and not finished, which `Juggernaut.Peer.Runner.running/1`
  reads when the job passes its deadline, so a timeout names the test that hung.

  ExUnit stops its formatters before `ExUnit.run/1` returns, and a formatter handles its
  casts in order, so every message has been sent when the run returns.

  This module runs inside workers and is never mutated.
  """

  use GenServer

  alias Juggernaut.Peer.TestOutput

  @message_limit 2_000

  @typedoc "A finished test as the job reports it."
  @type outcome :: %{
          id: {module(), atom()},
          state: :passed | :failed | :excluded | :skipped | :invalid,
          time_us: non_neg_integer(),
          failure:
            nil
            | %{
                kind: atom(),
                exception: module() | nil,
                message: String.t(),
                output: String.t() | nil
              }
        }

  @impl GenServer
  def init(opts) do
    {:ok,
     %{
       collector: Keyword.get(opts, :juggernaut_collector),
       job: opts[:juggernaut_job],
       running: opts[:juggernaut_running],
       output: opts[:juggernaut_output]
     }}
  end

  @impl GenServer
  def handle_cast({:test_started, %ExUnit.Test{module: module, name: name}}, state) do
    started(state, {:test, {module, name}})
    notify(state, {:juggernaut_started, state.job, {module, name}})
  end

  def handle_cast({:test_finished, %ExUnit.Test{module: module, name: name} = test}, state) do
    finished(state, {:test, {module, name}})
    notify(state, {:juggernaut_test, state.job, outcome(test, output(state, {module, name}))})
  end

  def handle_cast({:module_started, %ExUnit.TestModule{name: name}}, state) do
    started(state, {:module, name})
    {:noreply, state}
  end

  def handle_cast({:module_finished, %ExUnit.TestModule{name: name}}, state) do
    finished(state, {:module, name})
    {:noreply, state}
  end

  def handle_cast(:max_failures_reached, state),
    do: notify(state, {:juggernaut_max_failures, state.job})

  def handle_cast({:suite_finished, _times}, state),
    do: notify(state, {:juggernaut_suite_finished, state.job})

  def handle_cast(_event, state), do: {:noreply, state}

  # What runs now, for a job past its deadline (`Juggernaut.Peer.Runner.running/1`): a
  # write to the job's table, which the job process owns and which goes with it.
  defp started(%{running: nil}, _key), do: :ok

  defp started(%{running: table}, key),
    do: write(fn -> :ets.insert(table, {key, System.unique_integer([:monotonic])}) end)

  defp finished(%{running: nil}, _key), do: :ok
  defp finished(%{running: table}, key), do: write(fn -> :ets.delete(table, key) end)

  # A table gone with its job never stops the formatter.
  defp write(fun) do
    fun.()
  rescue
    ArgumentError -> :ok
  end

  # What the test wrote itself, taken (so forgotten) for every test, kept for none that
  # passed.
  defp output(%{output: nil}, _id), do: nil
  defp output(%{output: device}, id), do: TestOutput.take(device, id)

  defp notify(%{collector: nil} = state, _message), do: {:noreply, state}

  defp notify(%{collector: pid} = state, message) do
    send(pid, message)
    {:noreply, state}
  end

  @doc """
  A finished `ExUnit.Test` as a small map that crosses the peer connection cheaply. A
  failure carries `output`, what the test wrote itself (`Juggernaut.Peer.TestOutput`), or
  `nil`.
  """
  @spec outcome(ExUnit.Test.t(), String.t() | nil) :: outcome()
  def outcome(%ExUnit.Test{module: module, name: name, state: state, time: time}, output \\ nil) do
    failure = with %{} = failure <- failure(state), do: Map.put(failure, :output, output)
    %{id: {module, name}, state: state_name(state), time_us: time, failure: failure}
  end

  defp state_name(nil), do: :passed
  defp state_name({tag, _detail}), do: tag

  defp failure({:failed, [{kind, reason, _stack} | _rest]}) do
    %{kind: kind_name(kind), exception: exception(reason), message: message(kind, reason)}
  end

  defp failure(_state), do: nil

  # `{:EXIT, pid}` (a linked process exited) loses its pid: the pid means nothing on the
  # controller and changes from run to run.
  defp kind_name({:EXIT, _pid}), do: :EXIT
  defp kind_name(kind), do: kind

  defp exception(%{__exception__: true, __struct__: module}), do: module
  defp exception(_reason), do: nil

  defp message(kind, reason) do
    kind
    |> Exception.format_banner(reason)
    |> String.slice(0, @message_limit)
  rescue
    _unformattable -> "unformattable failure"
  end
end
