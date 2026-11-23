defmodule Mix.Tasks.Juggernaut.Check do
  @shortdoc "Re-runs named mutants now and reports whether each is killed"

  use Mix.Task

  alias Juggernaut.CLI
  alias Juggernaut.Config
  alias Juggernaut.Engine
  alias Juggernaut.View.Brief

  @behaviour Juggernaut.CLI.Task

  @cli [
    options: [
      format: CLI.format_option([:human, :agent, :json]),
      seed: [type: :non_neg_integer, doc: "ExUnit seed (random and recorded if absent)."],
      server: [type: :boolean, default: true, doc: "Never attach to a running server."]
    ],
    positional: {1, :infinity}
  ]

  @moduledoc """
  Re-runs the named mutants now, usually after adding a test.

      mix juggernaut.check ID... [--format human|agent|json] [--seed N] [--no-server]

  Uses the warm server's pool when one is reachable, otherwise a pool of
  `min(workers, number of ids)`. An id is a short id
  (`Grant.check/2:relational:4be1c09`), its hash part, or a unique hex prefix of at least
  four characters. The result cache is not written.

  ## Example

      mix juggernaut.check 4be1c09 Grant.check/2:relational:91aa0e2 --format agent

  ## Options

  #{Juggernaut.CLI.Options.docs(@cli)}

  ## Exit codes

    * 0 - every named mutant is killed (or ignored, or triaged equivalent)
    * 1 - a named mutant survived
    * 2 - an unknown or ambiguous id, or another usage error
    * 3 - infrastructure or harness error
  """

  @impl Mix.Task
  def run(argv), do: CLI.main(__MODULE__, argv)

  @impl Juggernaut.CLI.Task
  def cli, do: @cli

  @impl Juggernaut.CLI.Task
  def execute(opts, ids, ctx) do
    format = Keyword.get(opts, :format, :human)

    with :ok <- supported(format),
         {:ok, config} <- Config.load(ctx.root, ctx.env),
         :ok <- Config.check_env(config, ctx.env),
         {:ok, checked} <- Engine.check(request(opts, ids, config, ctx)) do
      code = exit_code(checked)
      Mix.shell().info(render(format, checked, code))
      {:ok, code}
    end
  end

  defp supported(:json), do: CLI.unavailable(__MODULE__, "V1 (--format json)")
  defp supported(_format), do: :ok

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
  end

  defp progress({:phase, _name, _ms} = event, print), do: print.(Brief.progress(event))
  defp progress(_event, _print), do: :ok

  @doc """
  The exit code of a check: 3 when a named mutant hit a harness error, 1 when one
  survived or no test covers it, else 0 (killed, ignored, equivalent, or a mutant that
  does not compile).
  """
  @spec exit_code(%{mutants: list(), results: map()}) :: 0..3
  def exit_code(%{mutants: mutants, results: results}) do
    statuses = Enum.map(mutants, &results[&1.id].status)

    cond do
      :harness_error in statuses -> 3
      Enum.any?(statuses, &(&1 in [:survived, :no_coverage])) -> 1
      true -> 0
    end
  end

  defp render(:agent, checked, code) do
    Jason.encode!(
      Jason.OrderedObject.new([
        {"format", 1},
        {"kind", "check"},
        {"exit_code", code},
        {"mutants", Enum.map(checked.mutants, &Brief.mutant(&1, checked.results[&1.id]))}
      ])
    )
  end

  defp render(:human, checked, code) do
    lines = Enum.map(checked.mutants, &line(&1, checked.results[&1.id]))
    Enum.join(lines ++ ["exit #{code}"], "\n")
  end

  defp line(mutant, %{status: :killed} = result) do
    by = if result.killed_by, do: " by #{result.killed_by.id}", else: ""
    "#{mutant.id}: killed (#{result.kill_kind})#{by}"
  end

  defp line(mutant, result) do
    reason = if result.reason, do: " (#{result.reason})", else: ""
    "#{mutant.id}: #{result.status}, #{length(result.tests)} tests ran#{reason}"
  end
end
