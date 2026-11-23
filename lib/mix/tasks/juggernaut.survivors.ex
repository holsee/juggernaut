defmodule Mix.Tasks.Juggernaut.Survivors do
  @shortdoc "Lists the survivors (and NoCoverage) of a run"

  use Mix.Task

  alias Juggernaut.CLI
  alias Juggernaut.CLI.Inputs
  alias Juggernaut.View.Survivors

  @behaviour Juggernaut.CLI.Task

  @cli [
    options: [
      run: [type: :run_ref, default: "latest", doc: "Run id, `latest` or `latest~N`."],
      group_by: [type: {:enum, [:module, :file, :operator]}, default: :file, doc: "Grouping."],
      format: CLI.format_option([:human, :agent, :markdown, :github]),
      page: [type: :pos_integer, default: 1, doc: "Page to show."],
      per_page: [type: :pos_integer, default: 20, doc: "Survivors per page."],
      core_only: [type: :boolean, doc: "Only survivors in core files and modules."]
    ],
    positional: {0, 0}
  ]

  @moduledoc """
  Lists the survivors (and NoCoverage mutants) of a run, core first. It reports; it does
  not gate. When more survivors exist than fit on the page, the output says so and names
  the command for the next page: nothing is silently cut. With `--format github` every
  survivor is printed as an annotation (no grouping or paging).

      mix juggernaut.survivors [--run RUN] [--group-by module|file|operator] [--format ...]

  ## Options

  #{Juggernaut.CLI.Options.docs(@cli)}

  ## Exit codes

    * 0 - listed (whatever the survivors)
    * 2 - unknown run, or another usage error
  """

  @impl Mix.Task
  def run(argv), do: CLI.main(__MODULE__, argv)

  @impl Juggernaut.CLI.Task
  def cli, do: @cli

  @impl Juggernaut.CLI.Task
  def execute(opts, [], ctx) do
    with {:ok, run} <- Inputs.load_run(ctx, opts[:run]),
         {:ok, view_opts} <- Inputs.view_options(ctx, run, Keyword.take(opts, [:page, :per_page])) do
      listing = [group_by: opts[:group_by], core_only: opts[:core_only] == true]
      Inputs.print(Survivors.render(opts[:format], run, view_opts, listing))
    end
  end
end
