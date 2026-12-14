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

  alias Juggernaut.Error
  alias Juggernaut.Mutant
  alias Juggernaut.Result
  alias Juggernaut.Run
  alias Juggernaut.Summary
  alias Juggernaut.View
  alias Juggernaut.View.Human

  @clear "\r\e[2K"

  # Harness errors named one by one on stderr at the end of a run; the rest are counted.
  @listed 10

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
    do:
      {[
         {:stdout, Human.summary(run, live.opts)}
         | harness_errors(run) ++ unproven(run) ++ invalid(run)
       ], %{live | finished?: true}}

  defp step(event, live), do: {notice(event, live.tty?), track(event, live)}

  @doc """
  The stderr lines that end a run with harness errors (exit 3), in every format: how
  many mutants hit one, each of the first #{@listed} with its file, line and the first
  line of its reason, the survivors' counts with whether the thresholds fail on them
  (exit 3 outranks the gate's exit 1), then their category and whether a retry can help
  (`View.harness_error/2`), and when a control failed with more than one worker, a hint
  that tests may share files (`Juggernaut.Error.shared_files_hint/0`). Nothing for any other
  run.
  """
  @spec harness_errors(Run.t()) :: output()
  def harness_errors(%Run{summary: %Summary{counts: %{harness_error: n} = counts}} = run)
      when n > 0 do
    errors =
      for %Mutant{} = m <- run.mutants,
          match?(%Result{status: :harness_error}, run.results[m.id]),
          do: m

    {listed, rest} = Enum.split(errors, @listed)

    lines =
      [
        "error: #{View.count(n, "mutant", "mutants")} hit a harness error, so the run exits 3; " <>
          "this is not a verdict on the tests:"
        | Enum.map(listed, &"  #{&1.id} at #{&1.file}:#{Mutant.line(&1)}: #{reason(run, &1)}")
      ] ++
        more(length(rest)) ++
        [survivors(counts, run.summary.failures) | kind(run)] ++ shared_files(run, errors)

    [{:stderr, Enum.map(lines, &[&1, ?\n])}]
  end

  def harness_errors(%Run{}), do: []

  @doc """
  The stderr lines that end a run with unproven mutants (not decided, whatever the
  reason), in every format: how many, then each file with its count, core files first and
  named so, and the first line of one of its reasons (`View.unproven/1`), so a run says
  that no test was shown to catch that code whether or not they fail it (a core file with
  one fails the `unproven` rule unless `unproven: :warn`; those left by deaths by signal
  or by timeout kills that did not repeat can make the run incomplete). Nothing for any
  other run, nor for one recorded before the status.
  """
  @spec unproven(Run.t()) :: output()
  def unproven(%Run{summary: %Summary{counts: %{unproven: n}}} = run) when n > 0 do
    lines =
      [
        "warning: #{View.count(n, "mutant is", "mutants are")} unproven: they were not decided, " <>
          "so they are not scored, and no test was shown to catch the code they change:"
        | Enum.map(View.unproven(run), &unproven_file/1)
      ] ++ ["not_scored in the agent document lists each one with its reason"]

    [{:stderr, Enum.map(lines, &[&1, ?\n])}]
  end

  def unproven(%Run{}), do: []

  @doc """
  The stderr lines that end a run with invalid mutants (HOL-382), in every format. Those
  the compiler rejected: how many, then each one (the first ten) with its operator and the
  first line of the compiler's error; they were dropped, not scored, and each is a mutator
  bug to report, or, inside a macro's own language, a macro to list in `raw_calls`. Those
  the build cannot include by design: one note (`View.limit_line/1`). Nothing for any
  other run.
  """
  @spec invalid(Run.t()) :: output()
  def invalid(%Run{} = run) do
    lines = rejected(run, View.rejected_mutants(run)) ++ limit(View.limit_line(run))
    if lines == [], do: [], else: [{:stderr, Enum.map(lines, &[&1, ?\n])}]
  end

  defp rejected(_run, []), do: []

  defp rejected(run, rejected) do
    {listed, rest} = Enum.split(rejected, @listed)

    [
      "warning: " <> View.invalid_count(length(rejected)) <> ":"
      | Enum.map(listed, fn {m, _result} ->
          "  #{m.id} at #{View.invalid_site(m)}: #{reason(run, m)}"
        end)
    ] ++ invalid_more(length(rest))
  end

  defp limit(nil), do: []
  defp limit(line), do: ["note: " <> line]

  defp invalid_more(0), do: []

  defp invalid_more(n),
    do: ["  ... and #{n} more: invalid_mutants in the agent document lists every one"]

  defp unproven_file(file) do
    core = if file.core?, do: " (core)", else: ""
    such_as = if file.reason, do: ", such as: " <> String.slice(file.reason, 0, 300), else: ""
    "  #{file.file}#{core}: #{file.count}#{such_as}"
  end

  defp reason(run, mutant) do
    case run.results[mutant.id].reason do
      nil -> "no reason was recorded"
      reason -> reason |> String.split("\n", parts: 2) |> hd() |> String.slice(0, 300)
    end
  end

  # Counts with no harness_error result behind them (a hand-made run) have no kind.
  defp kind(run) do
    case View.harness_error(run.mutants, run.results) do
      nil -> []
      error -> [Error.retry_line(error.category, error.retry)]
    end
  end

  # HOL-177: with more than one worker, a failed control may be tests sharing files.
  defp shared_files(%Run{workers: workers} = run, errors)
       when is_integer(workers) and workers > 1 do
    control? =
      Enum.any?(errors, &match?({"control", _}, Error.reason_category(run.results[&1.id].reason)))

    if control?, do: ["hint: " <> Error.shared_files_hint()], else: []
  end

  defp shared_files(_run, _errors), do: []

  defp more(0), do: []
  defp more(n), do: ["  ... and #{n} more: not_scored in the agent document lists every one"]

  defp survivors(counts, failures) do
    counted = "survivors: #{counts.survived} survived, #{counts.no_coverage} with no coverage; "

    if Enum.any?(failures, &(&1.rule in [:core, :changed, :no_coverage])),
      do: counted <> "they are reported as in any run, and the thresholds fail on them too",
      else: counted <> "the thresholds pass on them"
  end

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

  defp location(%{file: file, line: nil}) when is_binary(file), do: " (#{file})"
  defp location(%{file: file} = warning) when is_binary(file), do: " (#{file}:#{warning[:line]})"
  defp location(_warning), do: ""

  defp frame(writes, %__MODULE__{tty?: false}), do: writes
  defp frame(writes, %__MODULE__{finished?: true}), do: [{:stderr, @clear} | writes]
  defp frame([], live), do: [{:stderr, [@clear, progress_line(live)]}]
  defp frame(writes, live), do: [{:stderr, @clear} | writes] ++ [{:stderr, progress_line(live)}]

  defp progress_line(live), do: IO.ANSI.format([:faint, progress(live)], live.opts.ansi)
end
