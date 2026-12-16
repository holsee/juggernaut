defmodule Juggernaut.View.Stream do
  @moduledoc """
  The NDJSON event stream (`--stream`, see the [agent output guide](agent-output.md)),
  format 1: one compact JSON object per line, each with `v`, `event`, `run_id` and `t_ms`
  (milliseconds since the run started) first.

  The runner describes what happens as `t:event/0` values; `lines/4` turns one into its
  lines. The same events drive the live terminal view (`Juggernaut.View.Live`), so both
  show the same run. A `mutant` event whose result is listed as a survivor is followed by
  a `survivor` line carrying the full agent survivor object; `run_finished` is followed by
  a `report` line holding the agent document when the `report` option is set
  (`--stream --format agent`).

  A `mutant` line's `test_lane` is the test lane of a kill (`unit`, or `integration`
  when only an integration test killed it), `null` otherwise; `run_finished` counts
  those in `counts.integration_only`.
  """

  alias Juggernaut.Mutant
  alias Juggernaut.Phase
  alias Juggernaut.Result
  alias Juggernaut.Run
  alias Juggernaut.View
  alias Juggernaut.View.Agent
  alias Juggernaut.View.JSON

  @version 1

  @typedoc "Something that happened in a run, as the views see it."
  @type event ::
          {:run_started, Run.t()}
          | {:phase_started, Phase.name()}
          | {:phase_finished, Phase.t()}
          | {:plan,
             %{
               mutants: non_neg_integer(),
               by_file: %{String.t() => non_neg_integer()},
               ignored: non_neg_integer()
             }}
          | {:reuse, %{reused: non_neg_integer(), recorded_ms: non_neg_integer()}}
          | {:worker,
             %{
               worker: non_neg_integer() | :boot,
               state: :up | :recycled | :down,
               reason: String.t() | nil,
               duration_ms: non_neg_integer() | nil
             }}
          | {:mutant, Mutant.t(), Result.t()}
          | {:boot_lane,
             %{mutants: non_neg_integer(), concurrency: pos_integer(), reason: String.t()}}
          | {:warning,
             %{
               code: atom(),
               message: String.t(),
               file: String.t() | nil,
               line: pos_integer() | nil
             }}
          | {:run_finished, Run.t()}

  @doc "The NDJSON lines (each ending in a newline) of one event."
  @spec lines(event(), String.t(), non_neg_integer(), keyword() | View.options()) :: iodata()
  def lines(event, run_id, t_ms, opts) do
    event
    |> objects(run_id, t_ms, View.options!(opts))
    |> Enum.map(&[JSON.encode!(&1), ?\n])
  end

  @doc "The JSON objects of one event, in line order."
  @spec objects(event(), String.t(), non_neg_integer(), keyword() | View.options()) ::
          [Jason.OrderedObject.t()]
  def objects(event, run_id, t_ms, opts) do
    opts = View.options!(opts)

    event
    |> bodies(opts)
    |> Enum.map(fn {name, body} ->
      JSON.object([{"v", @version}, {"event", name}, {"run_id", run_id}, {"t_ms", t_ms} | body])
    end)
  end

  defp bodies({:mutant, %Mutant{} = mutant, %Result{} = result}, opts) do
    line = {"mutant", mutant_body(mutant, result)}

    case View.survivor_status(result, opts.timeouts) do
      nil -> [line]
      status -> [line, {"survivor", survivor_body(mutant, result, status, opts)}]
    end
  end

  defp bodies({:run_finished, %Run{} = run}, opts) do
    finished = {"run_finished", finished_body(run, opts)}

    if opts.report,
      do: [finished, {"report", [{"document", Agent.document(run, opts)}]}],
      else: [finished]
  end

  defp bodies(event, _opts), do: body(event)

  defp body({:run_started, %Run{} = run}) do
    [
      {"run_started",
       [
         {"lane", run.lane},
         {"scope",
          JSON.object([
            {"kind", run.scope.kind},
            {"ref", run.scope.ref},
            {"files", run.scope.files},
            {"core", Map.get(run.scope, :core, false)}
          ])},
         {"commit", run.commit},
         {"dirty", run.dirty?},
         {"seed", run.seed},
         {"workers", run.workers},
         {"config_fingerprint", run.config_fingerprint}
       ]}
    ]
  end

  defp body({:phase_started, name}), do: [{"phase_started", [{"phase", name}]}]

  defp body({:phase_finished, %Phase{} = phase}),
    do: [{"phase_finished", [{"phase", phase.name}, {"duration_ms", phase.duration_ms}]}]

  defp body({:plan, plan}) do
    [
      {"plan",
       [
         {"mutants", plan.mutants},
         {"by_file", plan.by_file |> Enum.sort() |> JSON.object()},
         {"ignored", plan.ignored}
       ]}
    ]
  end

  defp body({:reuse, reuse}),
    do: [{"reuse", [{"reused", reuse.reused}, {"recorded_ms", reuse.recorded_ms}]}]

  defp body({:worker, worker}) do
    [
      {"worker",
       [
         {"worker", worker.worker},
         {"state", worker.state},
         {"reason", worker.reason},
         {"duration_ms", worker.duration_ms}
       ]}
    ]
  end

  defp body({:boot_lane, lane}) do
    [
      {"boot_lane",
       [
         {"mutants", lane.mutants},
         {"concurrency", lane.concurrency},
         {"reason", lane.reason}
       ]}
    ]
  end

  defp body({:warning, warning}) do
    [
      {"warning",
       [
         {"code", warning.code},
         {"message", warning.message},
         {"file", warning[:file]},
         {"line", warning[:line]}
       ]}
    ]
  end

  defp mutant_body(mutant, result) do
    [
      {"id", mutant.id},
      {"file", mutant.file},
      {"line", Mutant.line(mutant)},
      {"operator", mutant.operator},
      {"status", result.status},
      {"kill_kind", result.kill_kind},
      {"test_lane", result.test_lane},
      {"selection", result.selection},
      {"tests", length(result.tests)},
      {"duration_ms", result.duration_ms},
      {"worker", result.worker},
      {"reused", result.reused_from != nil},
      {"verified", result.verified}
    ]
  end

  defp survivor_body(mutant, result, status, opts),
    do: [{"survivor", Agent.survivor(mutant, result, status, opts)}]

  defp finished_body(run, opts) do
    %Jason.OrderedObject{values: summary} = Agent.summary(run, opts)
    summary = Map.new(summary)

    [
      {"verdict", summary["verdict"]},
      {"exit_code", summary["exit_code"]},
      {"error", summary["error"]},
      {"counts", summary["counts"]},
      {"durations_ms", summary["durations_ms"]}
    ]
  end
end
