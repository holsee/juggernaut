defmodule Mix.Tasks.Juggernaut.Server do
  @shortdoc "Not yet available: runs the warm worker pool as a daemon that other tasks attach to"

  use Mix.Task

  alias Juggernaut.CLI

  @behaviour Juggernaut.CLI.Task

  @cli [
    options: [
      workers: [type: :pos_integer, doc: "Pool size (default from `.juggernaut.exs`)."],
      idle_timeout: [
        type: :duration,
        default: "30m",
        doc: "Stop after this long without requests; `0` means never."
      ],
      watch: [type: :boolean, doc: "Also run the inner lane on every saved change."],
      stop: [type: :boolean, doc: "Stop the running server."],
      status: [type: :boolean, doc: "Show the running server's address, pool and queue."]
    ],
    positional: {0, 0},
    exclusive: [[:stop, :status, :watch]]
  ]

  @moduledoc """
  **Not yet available.** The task checks its arguments, then exits 2 naming the slice
  it waits for; what follows describes it as designed.

  Starts the single warm daemon for this checkout: one pool of test workers and a job
  queue. `mix juggernaut` and `mix juggernaut.check` attach to it when it is reachable
  (unless given `--no-server`), which skips booting workers for each run.

      mix juggernaut.server [--workers N] [--idle-timeout DURATION] [--watch]
      mix juggernaut.server --status
      mix juggernaut.server --stop

  It listens on `127.0.0.1` only and requires the token in
  `_build/juggernaut/server/token`.

  ## Options

  #{Juggernaut.CLI.Options.docs(@cli)}

  ## Exit codes

    * 0 - stopped cleanly
    * 2 - a server is already running (its address is printed), or a usage error
    * 3 - the pool failed to boot
  """

  @impl Mix.Task
  def run(argv), do: CLI.main(__MODULE__, argv)

  @impl Juggernaut.CLI.Task
  def cli, do: @cli

  @impl Juggernaut.CLI.Task
  def execute(_opts, _args, _ctx), do: CLI.unavailable(__MODULE__, "S1")
end
