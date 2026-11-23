defmodule Juggernaut.Telemetry do
  @moduledoc """
  The `:telemetry` events Juggernaut emits (`DESIGN.md` §15). Names and metadata keys are
  a public API: a rename is a breaking change.

  | Event | Measurements | Metadata |
  | --- | --- | --- |
  | `[:juggernaut, :run, :start \\| :stop \\| :exception]` | `duration` on stop (native) | `run_id`, `lane`, `scope`; stop adds `verdict`, `exit_code`, `counts` |
  | `[:juggernaut, :phase, :start \\| :stop \\| :exception]` | `duration` | `run_id`, `phase` |
  | `[:juggernaut, :mutant, :stop]` | `duration` (native), `tests` | `run_id`, `mutant_id`, `operator`, `status`, `kill_kind`, `selection`, `worker`, `reused?` |
  | `[:juggernaut, :worker, :up \\| :recycle \\| :down]` | `duration` (native) | `run_id`, `worker`, `reason` |
  | `[:juggernaut, :cache, :lookup]` | `hits`, `misses`, `recorded_ms` | `run_id` |

  Spans use `:telemetry.span/3`, so start carries `monotonic_time` and `system_time`,
  and a `telemetry_span_context` pairs start with stop. Stop metadata always includes the
  start metadata. Mutant events are emitted by the controller, never by a worker node
  (a dying worker emits nothing).

  Handlers run in the emitting process: attach cheap ones. `attach_forwarder/2` sends
  every event to a process as `{:juggernaut_telemetry, event, measurements, metadata}`.
  """

  alias Juggernaut.Phase

  @prefix :juggernaut
  @span_suffixes [:start, :stop, :exception]
  @worker_events [:up, :recycle, :down]
  @phases Phase.names()

  @doc "Every event name Juggernaut emits."
  @spec events() :: [[atom()]]
  def events do
    for(kind <- [:run, :phase], suffix <- @span_suffixes, do: [@prefix, kind, suffix]) ++
      [[@prefix, :mutant, :stop]] ++
      for(event <- @worker_events, do: [@prefix, :worker, event]) ++
      [[@prefix, :cache, :lookup]]
  end

  @doc """
  Runs `fun` inside the run span. `meta` needs `run_id`, `lane` and `scope`; `fun`
  returns `{result, stop_meta}` (usually `verdict`, `exit_code`, `counts`). Returns
  `result`.
  """
  @spec span_run(map(), (-> {term(), map()})) :: term()
  def span_run(%{run_id: _, lane: _, scope: _} = meta, fun) do
    :telemetry.span([@prefix, :run], meta, fn ->
      {result, stop_meta} = fun.()
      {result, Map.merge(meta, stop_meta)}
    end)
  end

  @doc """
  Runs `fun` inside a phase span and returns `{result, duration_ms}`.
  """
  @spec span_phase(String.t(), Phase.name(), (-> term())) :: {term(), non_neg_integer()}
  def span_phase(run_id, phase, fun)
      when is_binary(run_id) and phase in @phases and is_function(fun, 0) do
    meta = %{run_id: run_id, phase: phase}
    started = System.monotonic_time()
    result = :telemetry.span([@prefix, :phase], meta, fn -> {fun.(), meta} end)
    {result, System.convert_time_unit(System.monotonic_time() - started, :native, :millisecond)}
  end

  @doc """
  Emits the outcome of one mutant. `info` holds `mutant_id`, `operator`, `status`,
  `kill_kind`, `selection`, `worker`, `reused?`, `duration_ms` and `tests` (the number
  of tests run).
  """
  @spec mutant_stop(String.t(), map()) :: :ok
  def mutant_stop(run_id, %{duration_ms: ms, tests: tests} = info) do
    measurements = %{duration: to_native(ms), tests: tests}

    meta =
      info
      |> Map.take([:mutant_id, :operator, :status, :kill_kind, :selection, :worker, :reused?])
      |> Map.put(:run_id, run_id)

    :telemetry.execute([@prefix, :mutant, :stop], measurements, meta)
  end

  @doc "Emits a worker event: `:up` (with its boot time), `:recycle` or `:down`."
  @spec worker(
          :up | :recycle | :down,
          String.t(),
          non_neg_integer() | :boot,
          String.t() | nil,
          non_neg_integer()
        ) ::
          :ok
  def worker(event, run_id, worker, reason, duration_ms) when event in @worker_events do
    :telemetry.execute(
      [@prefix, :worker, event],
      %{duration: to_native(duration_ms)},
      %{run_id: run_id, worker: worker, reason: reason}
    )
  end

  @doc "Emits the result-cache lookup counts of a run."
  @spec cache_lookup(String.t(), %{
          hits: non_neg_integer(),
          misses: non_neg_integer(),
          recorded_ms: non_neg_integer()
        }) ::
          :ok
  def cache_lookup(run_id, %{hits: _, misses: _, recorded_ms: _} = measurements) do
    :telemetry.execute([@prefix, :cache, :lookup], measurements, %{run_id: run_id})
  end

  @doc """
  Forwards every Juggernaut event to `pid` as
  `{:juggernaut_telemetry, event, measurements, metadata}`.
  """
  @spec attach_forwarder(term(), pid()) :: :ok | {:error, :already_exists}
  def attach_forwarder(handler_id, pid) when is_pid(pid) do
    :telemetry.attach_many(handler_id, events(), &__MODULE__.forward/4, pid)
  end

  @doc "Detaches a handler attached with `attach_forwarder/2`."
  @spec detach(term()) :: :ok | {:error, :not_found}
  def detach(handler_id), do: :telemetry.detach(handler_id)

  @doc false
  def forward(event, measurements, metadata, pid) do
    send(pid, {:juggernaut_telemetry, event, measurements, metadata})
  end

  defp to_native(ms), do: System.convert_time_unit(ms, :millisecond, :native)
end
