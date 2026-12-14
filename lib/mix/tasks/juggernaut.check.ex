defmodule Mix.Tasks.Juggernaut.Check do
  @shortdoc "Re-runs named mutants now and reports whether each is killed"

  use Mix.Task

  alias Juggernaut.CLI
  alias Juggernaut.CLI.Inputs
  alias Juggernaut.Config
  alias Juggernaut.Engine
  alias Juggernaut.Error
  alias Juggernaut.Run
  alias Juggernaut.Server.Client
  alias Juggernaut.Store
  alias Juggernaut.Store.Runs
  alias Juggernaut.View
  alias Juggernaut.View.Agent
  alias Juggernaut.View.MTE
  alias Juggernaut.View.Unfinished
  alias Mix.Tasks.Juggernaut, as: RunTask

  @behaviour Juggernaut.CLI.Task

  @cli [
    options: [
      format: CLI.format_option([:human, :agent, :json]),
      seed: [type: :non_neg_integer, doc: "ExUnit seed (random and recorded if absent)."],
      server: [
        type: :boolean,
        default: true,
        doc: "Never attach to a running server (`--no-server`)."
      ]
    ],
    positional: {1, :infinity}
  ]

  @moduledoc """
  Re-runs the named mutants now, usually after adding a test.

      mix juggernaut.check ID... [--format human|agent|json] [--seed N] [--no-server]

  Runs on the warm pool of `mix juggernaut.server` when one is running for this checkout
  (unless `--no-server`), else boots a pool of `min(workers, number of ids)`. `json` is
  the mutation-testing-elements report of the named mutants. A
  mutant killed only by a timeout counts as a survivor under `timeouts: :survived`, as it
  does in the gate. An id is a short id
  (`Grant.check/2:relational:4be1c09`), its hash part, or a unique hex prefix of at least
  four characters. The result cache is not written.

  ## Example

      mix juggernaut.check 4be1c09 Grant.check/2:relational:91aa0e2 --format agent

  ## Options

  #{Juggernaut.CLI.Options.docs(@cli)}

  ## Exit codes

    * 0 - every named mutant is killed, or the gate does not score it: ignored, triaged
      equivalent, or `compile_error` (it does not compile, so no test ran against it; its
      line says it was not killed)
    * 1 - a named mutant survived, no test covers it, or it was not decided (`unproven` or
      `pending`; its line says why)
    * 2 - an unknown or ambiguous id, or another usage error
    * 3 - infrastructure or harness error
  """

  @impl Mix.Task
  def run(argv), do: CLI.main(__MODULE__, argv)

  @impl Juggernaut.CLI.Task
  def cli, do: @cli

  @impl Juggernaut.CLI.Task
  def execute(opts, ids, ctx) do
    format = opts[:format]

    if RunTask.attach?(opts, ctx),
      do: attached(opts, ids, format, ctx),
      else: standalone(opts, ids, format, ctx)
  end

  defp attached(opts, ids, format, ctx) do
    case Client.attach("check", ctx.argv, ctx) do
      {:attached, code} -> {:ok, code}
      :none -> standalone(opts, ids, format, ctx)
      {:error, _error} = error -> error
    end
  end

  defp standalone(opts, ids, format, ctx) do
    with {:ok, config} <- Config.load(ctx.root, ctx.env),
         :ok <- Config.check_env(config, ctx.env),
         unfinished = Inputs.warn_unfinished(ctx, Runs.scored_id(Store.root(ctx.root))),
         {:ok, checked} <- Engine.check(request(opts, ids, config, ctx)) do
      checked = Map.put(checked, :unfinished_run, unfinished)
      Mix.shell().info(report(format, checked, config.timeouts))
      {:ok, exit_code(checked, config.timeouts)}
    end
  end

  defp request(opts, ids, config, ctx) do
    print = Map.get(ctx, :progress, fn line -> IO.puts(:stderr, line) end)

    %{
      root: ctx.root,
      env: ctx.env,
      config: config,
      ids: ids,
      seed: opts[:seed],
      plan_opts: Map.get(ctx, :plan_opts, []),
      deps_path: Map.get_lazy(ctx, :deps_path, &Mix.Project.deps_path/0),
      worker_opts: Map.get(ctx, :worker_opts, []),
      on_event: fn event -> progress(event, print) end
    }
    |> RunTask.put_pool(ctx)
  end

  defp progress({:phase_finished, phase}, print),
    do: print.("phase #{phase.name} #{View.duration(phase.duration_ms)}")

  defp progress(_event, _print), do: :ok

  @doc """
  The exit code of a check: 3 when a named mutant hit a harness error, 1 when one
  survived, no test covers it (or, under `timeouts: :survived`, it was killed only by a
  timeout, as the gate scores it) or it was not decided (unproven or pending), else 0
  (killed, ignored, equivalent, or a mutant that does not compile).
  """
  @spec exit_code(checked(), :killed | :survived) :: 0..3
  def exit_code(%{mutants: mutants, results: results}, timeouts \\ :killed) do
    found = Enum.map(mutants, &results[&1.id])

    cond do
      Enum.any?(found, &(&1.status == :harness_error)) -> 3
      Enum.any?(found, &(undecided?(&1) or survivor?(&1, timeouts))) -> 1
      true -> 0
    end
  end

  # Nothing is known of such a mutant, so the check cannot say that a test kills it.
  defp undecided?(%{status: status}), do: status in [:unproven, :pending]

  defp survivor?(%{status: status}, _timeouts) when status in [:survived, :no_coverage], do: true
  defp survivor?(%{status: :killed, kill_kind: :timeout}, :survived), do: true
  defp survivor?(_result, _timeouts), do: false

  @doc """
  The output of a check in `format` (`:human` or `:agent`), scored with `timeouts`. Each
  agent mutant carries `survivor`, whether it counts as a survivor (so a timeout kill
  under `timeouts: :survived` reads `"status": "killed"` with `"survivor": true`); the
  human line of such a kill says it counts as a survivor. The human line of a mutant that
  was not decided, or does not compile, says so instead of how many tests ran.
  """
  @typedoc "What `Juggernaut.Engine.check/1` returns: the mutants, their results and other fields, such as the boot lane's, with the run that left no record (`Juggernaut.CLI.Inputs.warn_unfinished/2`) as `unfinished_run`."
  @type checked :: %{
          required(:mutants) => list(),
          required(:results) => map(),
          optional(atom()) => term()
        }

  @spec report(:human | :agent | :json, checked(), :killed | :survived) ::
          String.t()
  def report(format, checked, timeouts \\ :killed) do
    render(format, checked, exit_code(checked, timeouts), timeouts)
  end

  defp render(:agent, checked, code, timeouts) do
    Jason.encode!(
      Jason.OrderedObject.new(
        [{"format", 1}, {"kind", "check"}, {"exit_code", code}] ++
          Unfinished.fields(checked[:unfinished_run]) ++
          [
            {"error", Agent.error(View.harness_error(checked.mutants, checked.results))},
            {"mutants", Enum.map(checked.mutants, &agent_mutant(&1, checked.results, timeouts))}
          ]
      )
    )
  end

  defp render(:json, checked, _code, timeouts) do
    run = Run.new(lane: :gate, scope: %{kind: :files, ref: nil, files: files(checked)})
    run = %{run | mutants: checked.mutants, results: checked.results}
    options = [timeouts: timeouts, unfinished_run: checked[:unfinished_run]]
    run |> MTE.render(options) |> IO.iodata_to_binary() |> String.trim_trailing()
  end

  defp render(:human, checked, code, timeouts) do
    lines = Enum.map(checked.mutants, &line(&1, checked.results[&1.id], timeouts))

    kind =
      case View.harness_error(checked.mutants, checked.results) do
        nil -> []
        error -> [Error.retry_line(error.category, error.retry)]
      end

    Enum.join(lines ++ kind ++ ["exit #{code}"], "\n")
  end

  defp files(checked), do: checked.mutants |> Enum.map(& &1.file) |> Enum.uniq() |> Enum.sort()

  defp agent_mutant(mutant, results, timeouts) do
    result = results[mutant.id]
    %Jason.OrderedObject{values: values} = document = Agent.mutant(mutant, result)
    %{document | values: values ++ [{"survivor", survivor?(result, timeouts)}]}
  end

  defp line(mutant, %{status: :killed} = result, timeouts) do
    by = if result.killed_by, do: " by #{result.killed_by.id}", else: ""
    "#{mutant.id}: killed (#{result.kill_kind})#{by}#{counted(result, timeouts)}"
  end

  defp line(mutant, result, _timeouts) do
    reason = if result.reason, do: " (#{result.reason})", else: ""
    "#{mutant.id}: #{outcome(result)}#{reason}"
  end

  defp outcome(%{status: :unproven, origin: origin}),
    do: "unproven (#{origin}): not decided, so the check fails"

  defp outcome(%{status: :pending}), do: "pending: not decided, so the check fails"

  defp outcome(%{status: :compile_error}) do
    "compile_error: not killed and not tested, because it does not compile; " <>
      "the gate does not score it"
  end

  defp outcome(result), do: "#{result.status}, #{length(result.tests)} tests ran"

  defp counted(result, timeouts) do
    if survivor?(result, timeouts),
      do: ", which counts as a survivor (timeouts: :survived)",
      else: ""
  end
end
