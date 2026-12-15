defmodule Mix.Tasks.Juggernaut.Compare do
  @shortdoc "Compares two runs (or a run and a Mutare report) mutant by mutant"

  use Mix.Task

  alias Juggernaut.CLI
  alias Juggernaut.CLI.Inputs
  alias Juggernaut.Compare
  alias Juggernaut.Config
  alias Juggernaut.Error
  alias Juggernaut.Import.MTE
  alias Juggernaut.View
  alias Mix.Tasks.Juggernaut.Profile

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
  Pairs the mutants of two runs by their stable key and reports status changes (the
  blocking class, killed in A and not killed in B on core code, whatever B's status, first), counts, scores,
  phase clock deltas and per-mutant duration deltas.

      mix juggernaut.compare RUN_A RUN_B [--format human|json|markdown]
      mix juggernaut.compare RUN --mutare REPORT.json [--allow-pending]

  With `--mutare`, the baseline (A) is an imported mutation-testing-elements report (Mutare
  or Stryker) and B is the run. Report ids are run-local, so mutants pair by file,
  location, operator family and replacement; unpaired mutants are listed and scores are
  shown under both formulas (Stryker, which Juggernaut uses, and Mutare, which leaves
  NoCoverage out). A report with Pending mutants is refused unless `--allow-pending`. A
  Mutare kill with a `statusReason` is counted as killed and flagged in doubt.

  Timeout kills, on either side, are scored as `.juggernaut.exs` says (`timeouts`): with
  `:survived`, a mutant A killed and B only timed out is a status change, and on core it
  is blocking.

  Kills that only an integration test made (`test_lanes`) are counted on each side, and
  a mutant killed on both sides by a different test lane (a unit test in A, only an
  integration test in B, or the other way) is listed as a test lane change: not
  blocking, but a unit test that stopped catching it.

  ## Options

  #{Juggernaut.CLI.Options.docs(@cli)}

  ## Exit codes

    * 0 - compared (no gating)
    * 2 - unknown run, unreadable report, invalid configuration, or another usage error
  """

  @impl Mix.Task
  def run(argv), do: CLI.main(__MODULE__, argv)

  @impl Juggernaut.CLI.Task
  def cli, do: @cli

  @impl Juggernaut.CLI.Task
  def execute(opts, args, ctx) do
    with :ok <- check_arity(opts[:mutare], length(args)),
         {:ok, config} <- Config.load(ctx.root, ctx.env),
         {:ok, a, b} <- sides(opts[:mutare], opts, args, ctx) do
      comparison = Compare.compare(a, b, timeouts: config.timeouts)
      Inputs.print(View.Compare.render(opts[:format], comparison))
    end
  end

  # A is the baseline: the first run, or the imported report.
  # Two runs: a later one that left no record is said once, not once a side.
  defp sides(nil, _opts, [text_a, text_b], ctx) do
    with {:ok, ref_a} <- Profile.run_ref([text_a]),
         {:ok, ref_b} <- Profile.run_ref([text_b]),
         {:ok, [a, b]} <- Inputs.load_runs(ctx, [ref_a, ref_b]),
         do: {:ok, Compare.side(a), Compare.side(b)}
  end

  defp sides(report, opts, [ref], ctx) do
    path = Path.expand(report, ctx.root)

    with {:ok, a} <- MTE.read(path, allow_pending: opts[:allow_pending] == true),
         {:ok, b} <- run_side(ref, ctx),
         do: {:ok, %{a | label: report}, b}
  end

  defp run_side(text, ctx) do
    with {:ok, ref} <- Profile.run_ref([text]),
         {:ok, run} <- Inputs.load_run(ctx, ref),
         do: {:ok, Compare.side(run)}
  end

  defp check_arity(nil, 2), do: :ok
  defp check_arity(nil, n), do: {:error, Error.usage("expected RUN_A RUN_B, got #{n} runs")}
  defp check_arity(_report, 1), do: :ok

  defp check_arity(_report, n),
    do: {:error, Error.usage("expected one RUN with --mutare, got #{n}")}
end
