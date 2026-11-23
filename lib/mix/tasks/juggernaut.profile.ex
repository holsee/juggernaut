defmodule Mix.Tasks.Juggernaut.Profile do
  @shortdoc "Shows where a run's time went"

  use Mix.Task

  alias Juggernaut.CLI
  alias Juggernaut.CLI.Options
  alias Juggernaut.Error

  @behaviour Juggernaut.CLI.Task

  @cli [
    options: [format: CLI.format_option([:human, :json])],
    positional: {0, 1}
  ]

  @moduledoc """
  Where a run's time went: phase clocks; per-mutant duration percentiles (p50, p90, p99,
  max) by selection reason; the slowest tests; worker utilisation and recycles; results
  reused and their recorded time; selection misses found by cold reconfirmation.

      mix juggernaut.profile [RUN] [--format human|json]

  `RUN` is a run id, `latest` (the default) or `latest~N`.

  ## Options

  #{Juggernaut.CLI.Options.docs(@cli)}

  ## Exit codes

    * 0 - shown
    * 2 - unknown run, or another usage error
  """

  @impl Mix.Task
  def run(argv), do: CLI.main(__MODULE__, argv)

  @impl Juggernaut.CLI.Task
  def cli, do: @cli

  @impl Juggernaut.CLI.Task
  def execute(_opts, args, _ctx) do
    with {:ok, _ref} <- run_ref(args) do
      CLI.unavailable(__MODULE__, "V2")
    end
  end

  @doc "The run named by the positional argument, `latest` when there is none."
  @spec run_ref([String.t()]) :: {:ok, Juggernaut.Store.Runs.ref()} | {:error, Error.t()}
  def run_ref([]), do: {:ok, {:latest, 0}}

  def run_ref([value]) do
    case Options.cast_run_ref(value) do
      {:ok, ref} -> {:ok, ref}
      {:error, reason} -> {:error, Error.usage("invalid RUN: " <> reason)}
    end
  end
end
