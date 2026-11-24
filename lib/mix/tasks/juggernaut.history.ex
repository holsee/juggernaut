defmodule Mix.Tasks.Juggernaut.History do
  @shortdoc "Not yet available: lists recorded runs, newest first"

  use Mix.Task

  alias Juggernaut.CLI

  @behaviour Juggernaut.CLI.Task

  @cli [
    options: [
      limit: [type: :pos_integer, default: 20, doc: "Runs to show."],
      format: CLI.format_option([:human, :json]),
      lane: [type: {:enum, [:inner, :gate, :release]}, doc: "Only runs of this lane."],
      since: [
        type: :string,
        value: "DATE",
        doc: "Only runs started on or after DATE (YYYY-MM-DD)."
      ]
    ],
    positional: {0, 0}
  ]

  @moduledoc """
  **Not yet available.** The task checks its arguments, then exits 2 naming the slice
  it waits for; what follows describes it as designed.

  One row per recorded run, newest first: id, date, actor, lane, scope, commit (and
  whether the tree was dirty), mutants, score, verdict, wall time, and the results reused
  from earlier runs with their recorded time.

      mix juggernaut.history [--limit N] [--format human|json] [--lane LANE] [--since DATE]

  ## Options

  #{Juggernaut.CLI.Options.docs(@cli)}

  ## Exit codes

    * 0 - listed
    * 2 - usage error
  """

  @impl Mix.Task
  def run(argv), do: CLI.main(__MODULE__, argv)

  @impl Juggernaut.CLI.Task
  def cli, do: @cli

  @impl Juggernaut.CLI.Task
  def execute(_opts, _args, _ctx), do: CLI.unavailable(__MODULE__, "V2")
end
