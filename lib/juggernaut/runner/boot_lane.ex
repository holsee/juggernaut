defmodule Juggernaut.Runner.BootLane do
  @moduledoc """
  The boot lane (`DESIGN.md` §10.8): a mutant whose site runs while the app starts or the
  tests load is tested on a fresh worker booted with that mutant already on, since no
  job on a warm worker runs that code again.

  `run/2` starts a `Juggernaut.Pool.Worker` (index `:boot`) whose boot sets the switch
  before `app.start`. A boot that fails once the switch is on (the `start` or `tests`
  stage: the app does not start, or the test helpers or files do not load) is a kill of
  kind `:boot`. A boot that fails before (the `project` or `setup` stage) has nothing to
  do with the mutant: an infrastructure error. Otherwise the whole suite runs with the
  mutant on and `max_failures: 1`, and the job's result is returned for the runner to
  classify. The worker is stopped either way.
  """

  alias Juggernaut.Error
  alias Juggernaut.Pool.Worker

  @mutant_stages [:start, :tests]

  @type outcome ::
          {:killed, :boot, String.t()}
          | {:ran, map()}
          | {:error, Error.t()}

  @doc """
  Runs the mutant `switch` in the boot lane. Options:

    * `:tests` (required) - the runnable tests of the suite (`[{module, name}]`);
    * `:worker` (required) - `Juggernaut.Pool.Worker` options other than `:index`
      (`:sandbox`, `:env`, `:boot`, ...);
    * `:seed` (0), `:timeout_ms` (per test, 60 000), `:deadline_ms` (the job's, default
      the per-test timeout for each test).
  """
  @spec run(pos_integer(), keyword()) :: outcome()
  def run(switch, opts) do
    worker_opts = Keyword.fetch!(opts, :worker)
    boot = worker_opts |> Keyword.get(:boot, %{}) |> Map.put(:switch, switch)
    {:ok, worker} = Worker.start_link(Keyword.merge(worker_opts, index: :boot, boot: boot))

    try do
      worker |> Worker.ready() |> outcome(worker, switch, opts)
    after
      # Unlinked first: the caller must not take the shutdown exit, the peer must.
      Process.unlink(worker)
      GenServer.stop(worker, :shutdown)
    end
  end

  defp outcome({:error, %Error{details: %{stage: stage}} = error}, _worker, _switch, _opts)
       when stage in @mutant_stages,
       do: {:killed, :boot, error.message}

  defp outcome({:error, error}, _worker, _switch, _opts), do: {:error, error}

  defp outcome({:ok, _info}, worker, switch, opts) do
    tests = Keyword.fetch!(opts, :tests)
    timeout_ms = Keyword.get(opts, :timeout_ms, 60_000)

    job = %{
      only_test_ids: MapSet.new(tests),
      switch: switch,
      seed: Keyword.get(opts, :seed, 0),
      timeout_ms: timeout_ms,
      max_failures: 1
    }

    deadline = Keyword.get(opts, :deadline_ms, timeout_ms * max(length(tests), 1))

    case Worker.run(worker, job, deadline) do
      {:ok, result} -> {:ran, result}
      {:error, error} -> {:error, error}
    end
  end
end
