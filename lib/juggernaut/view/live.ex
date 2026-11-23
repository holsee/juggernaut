defmodule Juggernaut.View.Live do
  @moduledoc """
  The human view of a run as it goes (`DESIGN.md` §5.1): a quiet progress line, each
  survivor printed as soon as it is found, then the summary.

  A pure reducer over the run's events (`t:Juggernaut.View.Stream.event/0`): `handle/3`
  takes the state, one event and the milliseconds since the run started, and returns what
  to write and the new state. The caller writes each `{:stdout, iodata}` and
  `{:stderr, iodata}` in order.

  On a terminal (`tty: true`) the progress line (phase, mutants done of the planned total,
  killed, survived, workers, elapsed) is redrawn in place on stderr and cleared before
  anything else is written. Otherwise there are no redraws and no control sequences: one
  stderr line per phase, plan, worker recycle and warning. Survivors and the summary go to
  stdout either way.

  Options: `tty` (default `false`) and those of `Juggernaut.View`.
  """

  alias Juggernaut.Mutant
  alias Juggernaut.Result
  alias Juggernaut.Run
  alias Juggernaut.View
  alias Juggernaut.View.Human

  @clear "\r\e[2K"

  defstruct [
    :opts,
    :total,
    :workers,
    :phase,
    tty?: false,
    finished?: false,
    done: 0,
    killed: 0,
    survived: 0,
    t_ms: 0
  ]

  @type t :: %__MODULE__{
          opts: View.options(),
          total: non_neg_integer() | nil,
          workers: pos_integer() | nil,
          phase: atom() | nil,
          tty?: boolean(),
          finished?: boolean(),
          done: non_neg_integer(),
          killed: non_neg_integer(),
          survived: non_neg_integer(),
          t_ms: non_neg_integer()
        }

  @type output :: [{:stdout | :stderr, iodata()}]

  @doc "A live view. `tty: true` redraws a progress line on stderr."
  @spec new(keyword()) :: t()
  def new(opts \\ []) do
    {tty?, opts} = Keyword.pop(opts, :tty, false)
    %__MODULE__{tty?: tty?, opts: View.options!(opts)}
  end

  @doc "Takes one event at `t_ms`; returns what to write, in order, and the new state."
  @spec handle(t(), Juggernaut.View.Stream.event(), non_neg_integer()) :: {output(), t()}
  def handle(%__MODULE__{} = live, event, t_ms) do
    {writes, live} = step(event, %{live | t_ms: t_ms})
    {frame(writes, live), live}
  end

  @doc "The progress line of the current state, without control sequences."
  @spec progress(t()) :: String.t()
  def progress(%__MODULE__{} = live) do
    [
      live.phase && "#{live.phase}",
      "#{live.done}/#{live.total || "?"} mutants",
      "#{live.killed} killed",
      "#{live.survived} survived",
      live.workers && View.count(live.workers, "worker", "workers"),
      View.duration(live.t_ms)
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" · ")
  end

  defp step({:run_started, %Run{} = run}, live) do
    line =
      "juggernaut: run #{run.id} · #{run.lane} lane · #{View.scope(run)}" <>
        if(run.workers, do: " · " <> View.count(run.workers, "worker", "workers"), else: "")

    {[{:stderr, [line, ?\n]}], %{live | workers: run.workers}}
  end

  defp step({:phase_started, name}, live), do: {[], %{live | phase: name}}

  defp step({:phase_finished, phase}, live),
    do: {quiet(live, "phase #{phase.name} #{View.duration(phase.duration_ms)}"), live}

  defp step({:plan, plan}, live) do
    line =
      "plan: #{View.count(plan.mutants, "mutant", "mutants")} in " <>
        "#{View.count(map_size(plan.by_file), "file", "files")}, " <>
        "#{plan.ignored} ignored, #{plan.reused} reused"

    {[{:stderr, [line, ?\n]}], %{live | total: plan.mutants}}
  end

  defp step({:worker, %{state: :up}}, live), do: {[], live}

  defp step({:worker, worker}, live) do
    reason = if worker.reason, do: ": " <> worker.reason, else: ""
    {[{:stderr, "worker #{worker.worker} #{worker.state}#{reason}\n"}], live}
  end

  defp step({:mutant, %Mutant{} = mutant, %Result{} = result}, live) do
    live = %{live | done: live.done + 1}

    case View.survivor_status(result, live.opts.timeouts) do
      nil ->
        killed = if result.status == :killed, do: 1, else: 0
        {[], %{live | killed: live.killed + killed}}

      status ->
        block = [Human.survivor(mutant, result, status, live.opts), ?\n]
        {[{:stdout, block}], %{live | survived: live.survived + 1}}
    end
  end

  defp step({:warning, warning}, live) do
    at = if warning[:file], do: " (#{warning.file}:#{warning[:line]})", else: ""
    {[{:stderr, "warning: #{warning.message}#{at}\n"}], live}
  end

  defp step({:run_finished, %Run{} = run}, live),
    do: {[{:stdout, Human.summary(run, live.opts)}], %{live | finished?: true}}

  defp quiet(%__MODULE__{tty?: true}, _line), do: []
  defp quiet(_live, line), do: [{:stderr, [line, ?\n]}]

  defp frame(writes, %__MODULE__{tty?: false}), do: writes
  defp frame(writes, %__MODULE__{finished?: true}), do: [{:stderr, @clear} | writes]
  defp frame([], live), do: [{:stderr, [@clear, progress_line(live)]}]
  defp frame(writes, live), do: [{:stderr, @clear} | writes] ++ [{:stderr, progress_line(live)}]

  defp progress_line(live), do: IO.ANSI.format([:faint, progress(live)], live.opts.ansi)
end
