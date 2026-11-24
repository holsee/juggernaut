defmodule Mix.Tasks.Juggernaut.Compare do
  @shortdoc "Not yet available: compares two runs (or a run and a Mutare report) mutant by mutant"

  use Mix.Task

  alias Juggernaut.CLI
  alias Juggernaut.Error

  @behaviour Juggernaut.CLI.Task

  @cli [
    options: [
      mutare: [
        type: :string,
        value: "REPORT.json",
        doc: "Compare with a Mutare (mutation-testing-elements) report instead of a second run."
      ],
      allow_pending: [type: :boolean, doc: "Accept an imported report with Pending mutants."],
      format: CLI.format_option([:human, :json, :markdown])
    ],
    positional: {0, 2}
  ]

  @moduledoc """
  **Not yet available.** The task checks its arguments, then exits 2 naming the slice
  it waits for; what follows describes it as designed.

  Pairs the mutants of two runs by their stable key and reports status changes (the
  blocking class, killed in A and survived in B on core code, first), counts, scores,
  phase clock deltas and per-mutant duration deltas.

      mix juggernaut.compare RUN_A RUN_B [--format human|json|markdown]
      mix juggernaut.compare RUN --mutare REPORT.json [--allow-pending]

  With `--mutare`, the second side is an imported mutation-testing-elements report, paired
  by file, location, operator family and variant; unpaired mutants are listed and scores
  are shown under both formulas.

  ## Options

  #{Juggernaut.CLI.Options.docs(@cli)}

  ## Exit codes

    * 0 - compared (no gating)
    * 2 - unknown run, unreadable report, or another usage error
  """

  @impl Mix.Task
  def run(argv), do: CLI.main(__MODULE__, argv)

  @impl Juggernaut.CLI.Task
  def cli, do: @cli

  @impl Juggernaut.CLI.Task
  def execute(opts, args, _ctx) do
    with :ok <- check_arity(opts[:mutare], length(args)) do
      CLI.unavailable(__MODULE__, "V2")
    end
  end

  defp check_arity(nil, 2), do: :ok
  defp check_arity(nil, n), do: {:error, Error.usage("expected RUN_A RUN_B, got #{n} runs")}
  defp check_arity(_report, 1), do: :ok

  defp check_arity(_report, n),
    do: {:error, Error.usage("expected one RUN with --mutare, got #{n}")}
end
