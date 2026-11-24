defmodule Mix.Tasks.Juggernaut.Report do
  @shortdoc "Not yet available: writes the self-contained HTML dashboard of recorded runs"

  use Mix.Task

  alias Juggernaut.CLI

  @behaviour Juggernaut.CLI.Task

  @cli [
    options: [
      run: [type: :run_ref, default: "latest", doc: "The run shown first."],
      limit: [type: :pos_integer, default: 50, doc: "Runs that feed the trends."],
      output: [
        type: :string,
        value: "PATH",
        doc: "Where to write the page (default `_build/juggernaut/report/index.html`)."
      ]
    ],
    positional: {0, 0}
  ]

  @moduledoc """
  **Not yet available.** The task checks its arguments, then exits 2 naming the slice
  it waits for; what follows describes it as designed.

  Writes one HTML file with the dashboard of recorded runs: overview, code map, mutant
  inspector, test effectiveness, performance and trends. Styles, scripts and data are
  inline; the page makes no network requests. Prints the path written.

      mix juggernaut.report [--run RUN] [--limit N] [--output PATH]

  ## Options

  #{Juggernaut.CLI.Options.docs(@cli)}

  ## Exit codes

    * 0 - written
    * 2 - unknown run, or another usage error
  """

  @impl Mix.Task
  def run(argv), do: CLI.main(__MODULE__, argv)

  @impl Juggernaut.CLI.Task
  def cli, do: @cli

  @impl Juggernaut.CLI.Task
  def execute(_opts, _args, _ctx), do: CLI.unavailable(__MODULE__, "V3")
end
