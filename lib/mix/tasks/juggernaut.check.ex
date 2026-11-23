defmodule Mix.Tasks.Juggernaut.Check do
  @shortdoc "Re-runs named mutants now and reports whether each is killed"

  use Mix.Task

  alias Juggernaut.CLI

  @behaviour Juggernaut.CLI.Task

  @cli [
    options: [
      format: CLI.format_option([:human, :agent, :json]),
      seed: [type: :non_neg_integer, doc: "ExUnit seed (random and recorded if absent)."],
      server: [type: :boolean, default: true, doc: "Never attach to a running server."]
    ],
    positional: {1, :infinity}
  ]

  @moduledoc """
  Re-runs the named mutants now, usually after adding a test.

      mix juggernaut.check ID... [--format human|agent|json] [--seed N] [--no-server]

  Uses the warm server's pool when one is reachable, otherwise a pool of
  `min(workers, number of ids)`. An id is a short id
  (`Grant.check/2:relational:4be1c09`), its hash part, or a unique hex prefix of at least
  four characters. The result cache is not written.

  ## Example

      mix juggernaut.check 4be1c09 Grant.check/2:relational:91aa0e2 --format agent

  ## Options

  #{Juggernaut.CLI.Options.docs(@cli)}

  ## Exit codes

    * 0 - every named mutant is killed (or ignored, or triaged equivalent)
    * 1 - a named mutant survived
    * 2 - an unknown or ambiguous id, or another usage error
    * 3 - infrastructure or harness error
  """

  @impl Mix.Task
  def run(argv), do: CLI.main(__MODULE__, argv)

  @impl Juggernaut.CLI.Task
  def cli, do: @cli

  @impl Juggernaut.CLI.Task
  def execute(_opts, _ids, _ctx), do: CLI.unavailable(__MODULE__, "E6")
end
