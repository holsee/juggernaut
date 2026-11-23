defmodule Juggernaut.Runner.BootLane do
  @moduledoc """
  The boot lane (`DESIGN.md` §10.8): a mutant whose site runs while the app starts or the
  tests load is tested on a fresh worker booted with that mutant already on, since no
  job on a warm worker runs that code again.

  `run/2` starts a `Juggernaut.Pool.Worker` (index `:boot`) whose boot sets the switch
  before `app.start`, after marking a progress file (`Juggernaut.Peer.Boot.mark_switched/1`).
  How a failed boot counts (`boot_failure/2`):

    * it fails in the `start` or `tests` stage (the switch is on: the app does not
      start, or the test helpers or files do not load): a kill of kind `:boot`;
    * the peer is lost once the progress file is marked (the switch is on): it died
      (`System.halt/1`, a VM abort, exit 137) - a kill of kind `:crash` - or hung past
      the boot timeout - a kill of kind `:timeout` (`DESIGN.md` §10.7);
    * anything else fails before the switch is on (the `project` or `setup` stage, or a
      peer lost before the mark): nothing to do with the mutant, an infrastructure error.

  Otherwise the whole suite runs with the mutant on and `max_failures: 1`, and the job's
  result is returned for the runner to classify. The worker is stopped and the progress
  file removed either way.
  """

  alias Juggernaut.Error
  alias Juggernaut.Pool.Worker

  @mutant_stages [:start, :tests]

  @type outcome ::
          {:killed, :boot | :crash | :timeout, String.t()}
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
    progress = progress_path()
    worker_opts = Keyword.fetch!(opts, :worker)

    boot =
      worker_opts
      |> Keyword.get(:boot, %{})
      |> Map.merge(%{switch: switch, progress: progress})

    {:ok, worker} = Worker.start_link(Keyword.merge(worker_opts, index: :boot, boot: boot))

    try do
      worker |> Worker.ready() |> outcome(worker, switch, opts, progress)
    after
      # Unlinked first: the caller must not take the shutdown exit, the peer must.
      Process.unlink(worker)
      GenServer.stop(worker, :shutdown)
      File.rm(progress)
    end
  end

  defp progress_path do
    Path.join(System.tmp_dir!(), "juggernaut-boot-#{System.unique_integer([:positive])}")
  end

  defp outcome({:error, error}, _worker, _switch, _opts, progress),
    do: boot_failure(error, File.exists?(progress))

  defp outcome({:ok, _info}, worker, switch, opts, _progress) do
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

  @doc """
  How the boot-lane worker's boot `error` counts (see the module doc), given whether the
  switch was on (`switched?`: the progress file was marked) when the peer was lost.
  """
  @spec boot_failure(Error.t(), boolean()) :: outcome()
  def boot_failure(%Error{details: %{stage: stage}} = error, _switched?)
      when stage in @mutant_stages,
      do: {:killed, :boot, error.message}

  def boot_failure(%Error{details: %{stage: :peer, lost: :down}} = error, true),
    do: {:killed, :crash, error.message}

  def boot_failure(%Error{details: %{stage: :peer, lost: :timeout}} = error, true),
    do: {:killed, :timeout, error.message}

  def boot_failure(error, _switched?), do: {:error, error}
end
