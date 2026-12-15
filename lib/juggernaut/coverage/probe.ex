defmodule Juggernaut.Coverage.Probe do
  @moduledoc """
  The coverage probe (design notes §10.5): every test file run once on the warm pool with
  the switch in probe mode, to learn which tests run each site.

  Each test file is one job, so a hit the recorder owes to the job itself (`:job`: a
  `setup_all` process, an `on_exit` runner, a process either started) is owed to that
  file: the job ran nothing else. The files wait in one queue, longest first by the time
  each took when it was last probed (`order/2`), and each worker takes the next file as
  soon as it is free (HOL-600): the workers run at once, so a slow file holds up only its
  own worker, and is started first. With state the residue check cannot see (a private
  ETS table, a library process's state), which test the index credits with a site it
  reaches only through that state follows the order the files run in, which now follows
  each file's last probe time and, with several workers, which worker is free first.

  A probe job must pass: a test that fails, a job that cannot complete (harness error,
  deadline passed, dead peer) or a worker error stops the probe with an infrastructure
  error (exit 3), since the coverage of a broken job would be wrong. No worker takes a
  file after that; the others finish theirs, and of the files that failed, the first in
  the queue's order is named, so a failure names the same file however the workers ran.
  The error's details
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
  state recycles its worker once the worker has taken its next file, so the next file
  starts on a fresh worker and its first run stands, and a worker whose queue is empty
  is not recycled for nothing. The check before each job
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
  (`[{index, pid}]`). Options: `:costs` (µs by test file, the time its last probe took,
  for the order), `:seed` (0), `:timeout_ms` (per test, 60 000). Returns each file's
  hits, with a job's own hits as `{:file, file}`, its clock and worker.
  """
  @spec run([{pos_integer(), GenServer.server()}], %{String.t() => [id()]}, keyword()) ::
          {:ok, %{String.t() => file_result()}} | {:error, Error.t()}
  def run(workers, files, opts \\ []) do
    order = order(files, Keyword.get(opts, :costs, %{}))
    # The queue: the next file's place in `order`, and whether a job failed.
    queue = %{files: List.to_tuple(order), next: :atomics.new(2, signed: false)}

    workers
    |> Task.async_stream(&run_worker(&1, queue, files, opts),
      timeout: :infinity,
      max_concurrency: max(length(workers), 1)
    )
    |> Enum.map(fn {:ok, worker_result} -> worker_result end)
    |> outcome()
  end

  @doc false
  # The first file in order that failed, else every file's result.
  @spec outcome([{:ok, map()} | {:error, pos_integer(), Error.t()}]) ::
          {:ok, map()} | {:error, Error.t()}
  def outcome(worker_results) do
    case for({:error, n, error} <- worker_results, do: {n, error}) do
      [] -> {:ok, worker_results |> Enum.map(&elem(&1, 1)) |> Enum.reduce(%{}, &Map.merge/2)}
      failed -> {:error, failed |> Enum.min_by(&elem(&1, 0)) |> elem(1)}
    end
  end

  defp run_worker({index, pid}, queue, files, opts),
    do: take(queue, {index, pid}, nil, files, opts, %{})

  # The worker's next file, after the recycle the last one asked for (`tidy/3`).
  defp take(queue, {index, pid} = worker, last, files, opts, acc) do
    with {:ok, n, file} <- next(queue),
         :ok <- tidy(pid, last) do
      case run_file(pid, file, Map.fetch!(files, file), opts) do
        {:ok, result, left} ->
          acc = Map.put(acc, file, Map.put(result, :worker, index))
          take(queue, worker, left && {left, file, n}, files, opts, acc)

        {:error, failure} ->
          stop(queue, n, probe_error(file, index, failure))
      end
    else
      :empty -> {:ok, acc}
      {:error, {n, file, failure}} -> stop(queue, n, probe_error(file, index, failure))
    end
  end

  defp next(%{files: files, next: next}) do
    n = :atomics.add_get(next, 1, 1)

    if n <= tuple_size(files) and :atomics.get(next, 2) == 0,
      do: {:ok, n, elem(files, n - 1)},
      else: :empty
  end

  defp stop(%{next: next}, n, error) do
    :atomics.put(next, 2, 1)
    {:error, n, error}
  end

  defp run_file(pid, file, ids, opts) do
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
         {:ok, file_result} <- file_result(file, result) do
      {:ok, file_result, leaves(result)}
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

  # What a job left that its worker must be recycled for before its next file: nothing
  # when its drift recycled the worker already.
  defp leaves(%{left: [reason | _]} = result),
    do: if(!Worker.recycle_reason(result), do: reason)

  defp leaves(_result), do: nil

  # The recycle a worker's last job asked for, once the worker has taken its next file; a
  # recycle that fails is the failure of that job's file.
  defp tidy(_pid, nil), do: :ok

  defp tidy(pid, {reason, file, n}) do
    case pid
         |> Worker.recycle("a probe job left state a restore cannot put back: " <> reason)
         |> message() do
      :ok -> :ok
      {:error, failure} -> {:error, {n, file, failure}}
    end
  end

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
  The order in which `files` are probed: a file that was never probed (no cost in
  `costs`, µs by file) first, as it may be the longest; then longest first; by name on a
  tie.
  """
  @spec order(%{String.t() => [id()]}, %{String.t() => non_neg_integer()}) :: [String.t()]
  def order(files, costs) do
    files
    |> Map.keys()
    |> Enum.sort_by(fn file ->
      case Map.fetch(costs, file) do
        {:ok, cost} -> {1, -cost, file}
        :error -> {0, 0, file}
      end
    end)
  end
end
