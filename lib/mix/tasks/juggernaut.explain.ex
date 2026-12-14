defmodule Mix.Tasks.Juggernaut.Explain do
  @shortdoc "Shows one mutant of a run: diff, source, tests, kill kind"

  use Mix.Task

  alias Juggernaut.CLI
  alias Juggernaut.CLI.Inputs
  alias Juggernaut.View
  alias Juggernaut.View.Explain

  @behaviour Juggernaut.CLI.Task

  @cli [
    options: [
      run: [type: :run_ref, default: "latest", doc: "Run id, `latest` or `latest~N`."],
      format: CLI.format_option([:human, :agent])
    ],
    positional: {1, 1}
  ]

  @moduledoc """
  Shows one mutant from a run: location, operator and variant, unified diff, function
  source excerpt, status and kill kind, the killing test (`file:line`) or the tests that
  ran and passed, the selection reason, the nearest miss, any ignore or triage entry,
  where a reused result came from, and its duration.

      mix juggernaut.explain ID [--run RUN] [--format human|agent]

  ## Options

  #{Juggernaut.CLI.Options.docs(@cli)}

  ## Exit codes

    * 0 - shown
    * 2 - unknown id or run, or another usage error
  """

  @impl Mix.Task
  def run(argv), do: CLI.main(__MODULE__, argv)

  @impl Juggernaut.CLI.Task
  def cli, do: @cli

  @impl Juggernaut.CLI.Task
  def execute(opts, [id], ctx) do
    with {:ok, run, unfinished} <- Inputs.load_shown(ctx, opts[:run]),
         {:ok, mutant} <- View.find_mutant(run, id),
         {:ok, view_opts} <- Inputs.view_options(ctx, run, unfinished_run: unfinished) do
      Inputs.print(Explain.render(opts[:format], run, mutant, view_opts))
    end
  end
end
