defmodule Juggernaut.Runner.Classify do
  @moduledoc """
  What one job's result says about its mutant (design notes §10.7): a status and, for a
  kill, its kind and the killing test.

  The table below is golden-tested (`test/golden/status_table.md`); each row is one
  input shape, first match wins.

  | Job result | Status | Kill kind |
  | --- | --- | --- |
  | ran, every test passed | survived | |
  | ran, first failure `ExUnit.AssertionError` | killed | assertion |
  | ran, first failure `ExUnit.TimeoutError` | killed | timeout |
  | ran, first failure a linked process's exit (`{:EXIT, pid}`) | killed | crash |
  | ran, first failure another exception, a throw or an exit | killed | exception |
  | ran, `setup_all` failed (the test is invalid) | killed | exception |
  | past the job deadline (worker recycled) | killed | timeout |
  | worker died with the mutant on (`System.halt/1`, VM abort) | killed | crash |
  | worker died by a signal with the mutant on, once (the runner retries it) | killed | crash |
  | worker died by a signal twice, a fault the second time (SIGSEGV, SIGABRT, ...) | killed | crash |
  | worker died by a signal twice, from outside the second time (SIGKILL, SIGTERM, ...) | unproven | |
  | harness error (raised outside the tests, count mismatch) | harness_error | |
  | boot lane: app did not start, or test files did not load | killed | boot |
  | boot lane: worker died while starting with the mutant on | killed | crash |
  | boot lane: worker died by a signal while starting with the mutant on, once | killed | crash |
  | boot lane: worker hung while starting with the mutant on | killed | timeout |
  | boot lane: the suite ran | as a job result | |
  | boot lane: failed before the mutant was on | harness_error | |

  A job result is the map `Juggernaut.Pool.Worker.run/3` answers; a boot-lane outcome is
  `Juggernaut.Runner.BootLane.run/2`'s. The killing test is the first test reported
  failed. A worker that dies running a job with every mutant off (a control) is not
  classified here: the runner (`Juggernaut.Runner`) treats it as a failed control.

  A worker that dies by a signal with the mutant on (`Juggernaut.Pool.Signal`: the OOM
  killer, CI or `pkill` killed it, or the mutant faulted) is not decided by that death:
  the runner tries the mutant once more on a fresh worker (F6). A first death reads as a
  crash here, which the runner sets aside; the second decides (`died_twice/2`). A fault
  (`Juggernaut.Pool.Signal.fault?/1`) is the mutant's own doing, a crash kill naming the
  signal; a signal from outside the tests leaves the mutant `unproven`.
  """

  alias Juggernaut.Error
  alias Juggernaut.Pool.Signal
  alias Juggernaut.Result

  @outside ": a signal from outside the tests (the OOM killer, a CI timeout, pkill), so the " <>
             "mutant was never decided"

  @type test_id :: {module(), atom()}
  @type t :: %{
          status: Result.status(),
          kill_kind: Result.kill_kind() | nil,
          killed_by: test_id() | nil,
          reason: String.t() | nil,
          signals: [String.t()],
          origin: Result.origin() | nil
        }

  @doc "The status of a mutant from its job's result (see the module doc)."
  @spec job(map()) :: t()
  def job(%{status: :ok, outcomes: outcomes}) do
    case Enum.find(outcomes, &(&1.state in [:failed, :invalid])) do
      nil -> verdict(:survived, nil, nil, nil)
      outcome -> verdict(:killed, kind(outcome), outcome.id, failure_reason(outcome))
    end
  end

  def job(%{status: :timeout}),
    do: verdict(:killed, :timeout, nil, "the job passed its deadline; the worker was recycled")

  def job(%{status: :down, signal: signal} = result) when is_binary(signal),
    do: verdict(:killed, :crash, nil, "the worker died by #{signal}: #{result.reason}")

  def job(%{status: :down} = result),
    do: verdict(:killed, :crash, nil, "the worker died: #{Map.get(result, :reason, "unknown")}")

  def job(%{status: :harness_error} = result),
    do: verdict(:harness_error, nil, nil, Map.get(result, :message) || "harness error")

  @doc "The status of a mutant from its boot-lane outcome (see the module doc)."
  @spec boot(Juggernaut.Runner.BootLane.outcome()) :: t()
  def boot({:killed, kind, message}), do: verdict(:killed, kind, nil, message)

  def boot({:died, signal, message}),
    do: verdict(:killed, :crash, nil, "the worker died by #{signal} while starting: #{message}")

  def boot({:ran, result}), do: job(result)
  def boot({:error, %Error{message: message}}), do: verdict(:harness_error, nil, nil, message)

  @doc """
  The status of a mutant whose worker died by a signal twice, `first` then `second` (the
  second time on a fresh worker): a crash kill when `second` is a fault, else `unproven`
  (see the module doc, origin `:signal`), with both in `signals`.
  """
  @spec died_twice(String.t(), String.t()) :: t()
  def died_twice(first, second) do
    died =
      if first == second,
        do: "the worker died by #{second} twice, the second time on a fresh worker",
        else: "the worker died by #{first}, then by #{second} on a fresh worker"

    verdict =
      if Signal.fault?(second),
        do: verdict(:killed, :crash, nil, died),
        else: %{verdict(:unproven, nil, nil, died <> @outside) | origin: :signal}

    %{verdict | signals: [first, second]}
  end

  @doc "The kill kind of a failed test's outcome (`Juggernaut.Peer.Formatter.outcome/1`)."
  @spec kind(map()) :: Result.kill_kind()
  def kind(%{failure: %{exception: ExUnit.AssertionError}}), do: :assertion
  def kind(%{failure: %{exception: ExUnit.TimeoutError}}), do: :timeout
  def kind(%{failure: %{kind: :EXIT}}), do: :crash
  # An invalid test (its `setup_all` failed) carries no failure, so it lands here too.
  def kind(_failed), do: :exception

  defp failure_reason(%{failure: %{message: message}}), do: message
  # A failed outcome always carries its failure (`Juggernaut.Peer.Formatter`).
  defp failure_reason(%{state: :invalid}), do: "the module's setup_all failed"

  # `signals`: the deaths by signal the verdict rests on; only `died_twice/2` has any, and
  # the runner sets those of a retry that settled. `origin`: why an unproven verdict is
  # unproven; only `died_twice/2` makes one.
  defp verdict(status, kind, killed_by, reason) do
    %{
      status: status,
      kill_kind: kind,
      killed_by: killed_by,
      reason: reason,
      signals: [],
      origin: nil
    }
  end
end
