defmodule Mix.Tasks.Juggernaut.Survivors do
  @shortdoc "Lists the survivors (and NoCoverage) of a run"

  use Mix.Task

  alias Juggernaut.CLI
  alias Juggernaut.Config
  alias Juggernaut.Store
  alias Juggernaut.Store.Runs
  alias Juggernaut.View.SurvivorList

  @behaviour Juggernaut.CLI.Task

  @cli [
    options: [
      run: [type: :run_ref, default: "latest", doc: "Run id, `latest` or `latest~N`."],
      group_by: [type: {:enum, [:module, :file, :operator]}, default: :file, doc: "Grouping."],
      format: CLI.format_option([:human, :agent]),
      page: [type: :pos_integer, default: 1, doc: "Page to show."],
      per_page: [type: :pos_integer, default: 20, doc: "Survivors per page."],
      core_only: [type: :boolean, doc: "Only survivors in core files and modules."]
    ],
    positional: {0, 0}
  ]

  @moduledoc """
  Lists the survivors (and NoCoverage mutants) of a recorded run, core first, then by
  file and line, grouped within the page. It reports; it does not gate. When more
  survivors exist than fit on the page, the output says so and names the command for the
  next page (the agent document's `page.next`): nothing is silently cut. Timeouts count
  as survivors when the run was scored with `timeouts: :survived`, as in its gate (a run
  recorded before the setting was kept uses `.juggernaut.exs` as it is now).

      mix juggernaut.survivors [--run RUN] [--group-by module|file|operator]
        [--page N] [--per-page N] [--core-only] [--format human|agent]

  ## Options

  #{Juggernaut.CLI.Options.docs(@cli)}

  ## Exit codes

    * 0 - listed (whatever the survivors)
    * 2 - unknown run, invalid `.juggernaut.exs`, or another usage error
  """

  @impl Mix.Task
  def run(argv), do: CLI.main(__MODULE__, argv)

  @impl Juggernaut.CLI.Task
  def cli, do: @cli

  @impl Juggernaut.CLI.Task
  def execute(opts, [], ctx) do
    with {:ok, config} <- Config.load(ctx.root, ctx.env),
         {:ok, run} <- Runs.load(Store.root(ctx.root), opts[:run]) do
      listing =
        SurvivorList.listing(
          run,
          Keyword.take(opts, [:group_by, :page, :per_page]) ++
            [core_only: opts[:core_only] == true, timeouts: timeouts(run, config)]
        )

      Mix.shell().info(render(opts[:format], listing))
    end
  end

  @doc "The `timeouts` setting `run` was scored with, else `config`'s."
  @spec timeouts(Juggernaut.Run.t(), Config.t()) :: :killed | :survived
  def timeouts(%{summary: %{timeouts: timeouts}}, _config) when timeouts != nil, do: timeouts
  def timeouts(_run, config), do: config.timeouts

  defp render(:agent, listing), do: Jason.encode!(SurvivorList.agent(listing))
  defp render(:human, listing), do: SurvivorList.human(listing)
end
