defmodule Mix.Tasks.Juggernaut.History do
  @shortdoc "Lists recorded runs, newest first"

  use Mix.Task

  alias Juggernaut.CLI
  alias Juggernaut.CLI.Inputs
  alias Juggernaut.Store
  alias Juggernaut.Store.History
  alias Juggernaut.View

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
  One row per recorded run, newest first: id, date, actor, lane, scope, commit (and
  whether the tree was dirty), mutants, score, verdict, wall time, and the results reused
  from earlier runs with their recorded time. Then trends over the runs shown, oldest to
  newest, as sparklines (score, mutants, wall time, reused results). History lines this
  version cannot read are listed, never fatal.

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
  def execute(opts, [], ctx) do
    with {:ok, since} <- since(opts[:since]) do
      history = History.read(Store.root(ctx.root))
      filters = [limit: opts[:limit], lane: opts[:lane], since: since]
      Inputs.print(View.History.render(opts[:format], history, filters))
    end
  end

  @doc "The `--since` date, or `nil`; anything but `YYYY-MM-DD` is a usage error."
  @spec since(String.t() | nil) :: {:ok, Date.t() | nil} | {:error, Juggernaut.Error.t()}
  def since(nil), do: {:ok, nil}

  def since(text) do
    case Date.from_iso8601(text) do
      {:ok, date} ->
        {:ok, date}

      {:error, _} ->
        {:error,
         Juggernaut.Error.usage("invalid value for --since: expected YYYY-MM-DD, got: #{text}")}
    end
  end
end
