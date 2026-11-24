defmodule Mix.Tasks.Juggernaut.Explain do
  @shortdoc "Not yet available: shows one mutant of a run: diff, source, tests, kill kind"

  use Mix.Task

  alias Juggernaut.CLI

  @behaviour Juggernaut.CLI.Task

  @cli [
    options: [
      run: [type: :run_ref, default: "latest", doc: "Run id, `latest` or `latest~N`."],
      format: CLI.format_option([:human, :agent])
    ],
    positional: {1, 1}
  ]

  @moduledoc """
  **Not yet available.** The task checks its arguments, then exits 2 naming the slice
  it waits for; what follows describes it as designed.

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
  def execute(_opts, _args, _ctx), do: CLI.unavailable(__MODULE__, "V2")
end
