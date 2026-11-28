defmodule Juggernaut.View.Live do
  @moduledoc """
  The human view of a run as it goes (design notes §5.1): a quiet progress line, each
  survivor printed as soon as it is found, then the summary.

  A pure reducer over the run's events (`t:Juggernaut.View.Stream.event/0`): `handle/3`
  takes the state, one event and the milliseconds since the run started, and returns what
  to write and the new state. The caller writes each `{:stdout, iodata}` and
  `{:stderr, iodata}` in order.

  On a terminal (`tty: true`) the progress line (phase, mutants done of the planned total,
  killed, survived, no coverage when any, workers, elapsed; counted as the summary counts
  them, so a timeout kill is killed even when listed with the survivors) is redrawn in place on stderr and cleared before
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
    no_coverage: 0,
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
          no_coverage: non_neg_integer(),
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
      if(live.no_coverage > 0, do: "#{live.no_coverage} no coverage"),
      live.workers && View.count(live.workers, "worker", "workers"),
      View.duration(live.t_ms)
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" · ")
  end

  defp step({:mutant, %Mutant{} = mutant, %Result{} = result}, live),
    do: mutant(mutant, result, %{live | done: live.done + 1})

  defp step({:run_finished, %Run{} = run}, live),
    do: {[{:stdout, Human.summary(run, live.opts)}], %{live | finished?: true}}

  defp step(event, live), do: {notice(event, live.tty?), track(event, live)}

  defp mutant(mutant, result, live) do
    live = tally(result.status, live)

    case View.survivor_status(result, live.opts.timeouts) do
      nil -> {[], live}
      status -> {[{:stdout, [Human.survivor(mutant, result, status, live.opts), ?\n]}], live}
    end
  end

  defp tally(:killed, live), do: %{live | killed: live.killed + 1}
  defp tally(:survived, live), do: %{live | survived: live.survived + 1}
  defp tally(:no_coverage, live), do: %{live | no_coverage: live.no_coverage + 1}
  defp tally(_status, live), do: live

  defp track({:run_started, %Run{} = run}, live), do: %{live | workers: run.workers}
  defp track({:phase_started, name}, live), do: %{live | phase: name}
  defp track({:plan, plan}, live), do: %{live | total: plan.mutants}
  defp track(_event, live), do: live

  defp notice({:run_started, %Run{} = run}, _tty?) do
    line(
      "juggernaut: run #{run.id} · #{run.lane} lane · #{View.scope(run)}" <> workers(run.workers)
    )
  end

  defp notice({:phase_finished, phase}, false),
    do: line("phase #{phase.name} #{View.duration(phase.duration_ms)}")

  defp notice({:plan, plan}, _tty?) do
    line(
      "plan: #{View.count(plan.mutants, "mutant", "mutants")} in " <>
        "#{View.count(map_size(plan.by_file), "file", "files")}, " <>
        "#{plan.ignored} ignored"
    )
  end

  defp notice({:reuse, reuse}, _tty?) do
    line(
      "cache: #{View.count(reuse.reused, "result", "results")} reused" <>
        if(reuse.reused > 0, do: " (#{View.duration(reuse.recorded_ms)} recorded)", else: "")
    )
  end

  defp notice({:worker, %{state: state} = worker}, _tty?) when state != :up,
    do: line("worker #{worker.worker} #{state}" <> suffix(": ", worker.reason))

  defp notice({:boot_lane, lane}, _tty?), do: line("boot lane: " <> lane.reason)

  defp notice({:warning, warning}, _tty?),
    do: line("warning: #{warning.message}" <> location(warning))

  defp notice(_event, _tty?), do: []

  defp line(text), do: [{:stderr, [text, ?\n]}]

  defp workers(nil), do: ""
  defp workers(n), do: " · " <> View.count(n, "worker", "workers")

  defp suffix(_separator, nil), do: ""
  defp suffix(separator, text), do: separator <> text

  defp location(%{file: file} = warning) when is_binary(file), do: " (#{file}:#{warning[:line]})"
  defp location(_warning), do: ""

  defp frame(writes, %__MODULE__{tty?: false}), do: writes
  defp frame(writes, %__MODULE__{finished?: true}), do: [{:stderr, @clear} | writes]
  defp frame([], live), do: [{:stderr, [@clear, progress_line(live)]}]
  defp frame(writes, live), do: [{:stderr, @clear} | writes] ++ [{:stderr, progress_line(live)}]

  defp progress_line(live), do: IO.ANSI.format([:faint, progress(live)], live.opts.ansi)
end
