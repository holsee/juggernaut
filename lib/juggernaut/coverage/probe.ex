defmodule Juggernaut.Coverage.Probe do
  @moduledoc """
  The coverage probe (design notes §10.5): every test file run once on the warm pool with
  the switch in probe mode, to learn which tests run each site.

  Each test file is one job, so a hit the recorder owes to the job itself (`:job`: a
  `setup_all` process, an `on_exit` runner, a process either started) is owed to that
  file: the job ran nothing else. A worker runs its files one after another, and the
  workers run at once.

  `plan/3` can pack files longest first by their tests' durations, but a run passes none:
  every file costs the same, so each worker gets the same number of files, dealt out by
  name, however long they take.

  A probe job must pass: a test that fails, a job that cannot complete (harness error,
  deadline passed, dead peer) or a worker error stops the probe with an infrastructure
  error (exit 3), since the coverage of a broken job would be wrong. The error's details
  name the file, the worker and the `reason` (`tests_failed`, `harness_error`, `timeout`,
  `worker_down` or `worker_error`); failing tests add the tests and their failure
  messages (`Juggernaut.Failures.details/1`) and a `hint`; a job past its deadline adds
  `running`, the tests the peer was still running (or their module, outside its tests),
  which the message names too. The probe runs the tests in
  the sandbox, a copy of the project without `.git`, so a test that passes in the
  checkout but fails here depends on something the copy lacks. A job whose run
  drifted has recycled its worker, which is reported; its hits stand, since they were
  recorded before the drift was seen.

  A job that started on a worker holding state that earlier jobs left and a restore
  cannot put back (the peer's `residue`: a memo in a project server's state) may have
  recorded no hit for the sites that state spared, so its file would never be selected
  for their mutants. That file is probed again on a fresh worker (recycled first, unless
  the job's drift already recycled it), and the fresh job's hits stand.

  So that the next file seldom has to run twice, each probe job also reports what it
  leaves (the runner's `left`: the same check, after the job): a job that leaves such
  state recycles its worker at once when the worker has more files to probe, so the next
  file starts on a fresh worker and its first run stands. The check before each job
  still runs, for state that changes between jobs. A recycle then costs one boot, where
  it cost a boot and the next file's run; with spares (`Juggernaut.Pool.Worker`) the boot
  starts from a parked VM.
  """

  alias Juggernaut.Error
  alias Juggernaut.Failures
  alias Juggernaut.Peer.Switch
  alias Juggernaut.Pool.Worker

  @sandbox_hint "the probe runs the tests in the sandbox (_build/juggernaut/sandbox), a " <>
                  "copy of the project without .git: a test that passes in the checkout " <>
                  "but fails there depends on something the copy lacks"

  # Probe failures a retry can help: a deadline passed (a loaded host), a worker that died
  # or failed. Failing tests and a harness error repeat until their cause is fixed.
  @transient ["timeout", "worker_down", "worker_error"]

  @type id :: {module(), atom()}
  @type file_result :: %{
          hits: [{pos_integer(), Juggernaut.Coverage.Selection.label()}],
          us: non_neg_integer(),
          tests: non_neg_integer(),
          worker: pos_integer(),
          drift: [String.t()]
        }

  @doc """
  Probes `files` (`%{test_file => [id]}`, the runnable tests of each file) on `workers`
  (`[{index, pid}]`). Options: `:durations` (µs by test id, for packing), `:seed` (0),
  `:timeout_ms` (per test, 60 000). Returns each file's hits, with a job's own hits as
  `{:file, file}`, its clock and worker.
  """
  @spec run([{pos_integer(), GenServer.server()}], %{String.t() => [id()]}, keyword()) ::
          {:ok, %{String.t() => file_result()}} | {:error, Error.t()}
  def run(workers, files, opts \\ []) do
    files
    |> plan(Keyword.get(opts, :durations, %{}), length(workers))
    |> Enum.zip(workers)
    |> Task.async_stream(fn {planned, worker} -> run_worker(worker, planned, files, opts) end,
      timeout: :infinity,
      max_concurrency: max(length(workers), 1)
    )
    |> Enum.reduce_while({:ok, %{}}, fn
      {:ok, {:ok, results}}, {:ok, acc} -> {:cont, {:ok, Map.merge(acc, results)}}
      {:ok, {:error, error}}, _acc -> {:halt, {:error, error}}
    end)
  end

  defp run_worker({index, pid}, planned, files, opts) do
    last = length(planned)

    planned
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, %{}}, fn {file, n}, {:ok, acc} ->
      case run_file(pid, file, Map.fetch!(files, file), n < last, opts) do
        {:ok, result} -> {:cont, {:ok, Map.put(acc, file, Map.put(result, :worker, index))}}
        {:error, failure} -> {:halt, {:error, probe_error(file, index, failure)}}
      end
    end)
  end

  defp run_file(pid, file, ids, more?, opts) do
    timeout_ms = Keyword.get(opts, :timeout_ms, 60_000)

    job = %{
      only_test_ids: MapSet.new(ids),
      switch: Switch.probe(),
      seed: Keyword.get(opts, :seed, 0),
      timeout_ms: timeout_ms,
      max_failures: :infinity,
      left: true
    }

    deadline_ms = timeout_ms * max(length(ids), 1)

    with {:ok, result} <- run_job(pid, job, deadline_ms),
         {:ok, result} <- cold(pid, result, job, deadline_ms),
         :ok <- tidy(pid, result, more?) do
      file_result(file, result)
    end
  end

  defp run_job(pid, job, deadline_ms) do
    pid |> Worker.run(job, deadline_ms) |> message()
  end

  defp message({:error, %Error{message: message}}),
    do: {:error, {message, %{reason: "worker_error"}}}

  defp message(ok), do: ok

  # A job that entered holding earlier jobs' state runs again on a fresh worker.
  defp cold(pid, %{residue: [reason | _]} = result, job, deadline_ms) do
    with :ok <- fresh(pid, result, reason), do: run_job(pid, job, deadline_ms)
  end

  defp cold(_pid, result, _job, _deadline_ms), do: {:ok, result}

  # A job that left such state recycles its worker before the worker's next file (none
  # when it was the last, or when its drift recycled the worker already).
  defp tidy(pid, %{left: [reason | _]} = result, true) do
    if Worker.recycle_reason(result) do
      :ok
    else
      pid
      |> Worker.recycle("a probe job left state a restore cannot put back: " <> reason)
      |> message()
    end
  end

  defp tidy(_pid, _result, _more?), do: :ok

  # A drifted job has recycled its worker already.
  defp fresh(pid, result, reason) do
    if Worker.recycle_reason(result) do
      :ok
    else
      pid
      |> Worker.recycle("a probe job on a worker holding earlier jobs' state: " <> reason)
      |> message()
    end
  end

  @doc false
  @spec file_result(String.t(), map()) :: {:ok, map()} | {:error, {String.t(), map()}}
  def file_result(file, %{status: :ok, counts: %{failed: 0} = counts} = result) do
    {:ok,
     %{
       hits: Enum.map(result.hits, &owed(&1, file)),
       us: result.us,
       tests: counts.run,
       drift: result.drift
     }}
  end

  def file_result(_file, %{status: :ok, outcomes: outcomes}) do
    failing = Enum.filter(outcomes, &(&1.state in [:failed, :invalid]))
    failed = Enum.map(failing, & &1.id)

    message =
      "tests fail during the probe: #{inspect(failed, limit: 10)}" <> Failures.first(failing)

    details =
      failing
      |> Failures.details()
      |> Map.merge(%{reason: "tests_failed", hint: @sandbox_hint})

    {:error, {message, details}}
  end

  def file_result(_file, %{status: :harness_error, message: message}),
    do: {:error, {message, %{reason: "harness_error"}}}

  # The test that hung, when the peer said what it was running (`Worker.run/3`).
  def file_result(_file, %{status: :timeout, running: [_ | _] = tests}) do
    message = "the probe job passed its deadline while running #{inspect(tests)}"
    {:error, {message, %{reason: "timeout", running: Enum.map(tests, &inspect/1)}}}
  end

  def file_result(_file, %{status: :timeout, running_modules: [_ | _] = modules}) do
    message =
      "the probe job passed its deadline in #{inspect(modules)}, outside its tests " <>
        "(in setup_all or on_exit)"

    {:error, {message, %{reason: "timeout", running: Enum.map(modules, &inspect/1)}}}
  end

  def file_result(_file, %{status: :timeout}),
    do: {:error, {"the probe job passed its deadline", %{reason: "timeout"}}}

  def file_result(_file, %{status: :down, reason: reason}),
    do: {:error, {"the worker died during the probe job: #{reason}", %{reason: "worker_down"}}}

  defp owed({site, :job}, file), do: {site, {:file, file}}
  defp owed(hit, _file), do: hit

  defp probe_error(file, index, {message, details}) do
    Error.infrastructure(
      "the coverage probe failed on #{file} (worker #{index}): #{message}",
      Map.merge(details, %{
        category: "probe",
        retry: details.reason in @transient,
        phase: "probe",
        file: file,
        worker: index
      })
    )
  end

  @doc """
  The files of `files` packed into `n` lists, longest first by the sum of their tests'
  `durations` (each file to the list with the least total so far, the lower index on a
  tie; a file of the same cost by name).
  """
  @spec plan(%{String.t() => [id()]}, %{id() => non_neg_integer()}, pos_integer()) ::
          [[String.t()]]
  def plan(files, durations, n) do
    files
    |> Enum.map(fn {file, ids} ->
      {file, ids |> Enum.map(&Map.get(durations, &1, 0)) |> Enum.sum()}
    end)
    |> Enum.sort_by(fn {file, cost} -> {-cost, file} end)
    |> Enum.reduce(List.duplicate({0, []}, n), &place/2)
    |> Enum.map(fn {_load, planned} -> Enum.reverse(planned) end)
  end

  defp place({file, cost}, bins) do
    {_bin, index} =
      bins
      |> Enum.with_index()
      |> Enum.min_by(fn {{load, planned}, index} -> {load, length(planned), index} end)

    List.update_at(bins, index, fn {load, planned} -> {load + cost, [file | planned]} end)
  end
end
