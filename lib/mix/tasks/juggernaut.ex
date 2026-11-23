defmodule Mix.Tasks.Juggernaut do
  @shortdoc "Runs mutation testing on changed code (or --full) and gates on the score"

  use Mix.Task

  alias Juggernaut.CLI
  alias Juggernaut.Config
  alias Juggernaut.Error

  @behaviour Juggernaut.CLI.Task

  @cli [
    options: [
      changed: [
        type: :boolean,
        doc: "Every function in files changed vs the merge base of `base` and HEAD (the default)."
      ],
      since: [type: :string, value: "REF", doc: "Only function clauses changed since REF."],
      full: [type: :boolean, doc: "Every file under `paths`."],
      files: [
        type: :string,
        keep: true,
        value: "PATH",
        doc: "These files (globs allowed), whole."
      ],
      lane: [
        type: {:enum, [:inner, :gate, :release]},
        default: :gate,
        doc: "Preset of scope, operators, cache and control."
      ],
      format: CLI.format_option([:human, :agent, :json, :markdown, :github]),
      stream: [type: :boolean, doc: "NDJSON events on stdout as they happen."],
      fail_fast: [
        type: :boolean,
        doc: "Stop at the first mutant that fails a threshold (inner: on)."
      ],
      max_mutants: [type: :pos_integer, doc: "Run at most N mutants; the rest are pending."],
      budget: [type: :duration, doc: "Stop dispatching after this long (90s, 5m, 1h)."],
      workers: [type: :pos_integer, doc: "Pool size for this run."],
      cache: [type: :boolean, default: true, doc: "Do not read or write the result cache."],
      dry_run: [type: :boolean, doc: "List the planned mutants only; run nothing."],
      seed: [
        type: :non_neg_integer,
        doc: "ExUnit seed for every job (random and recorded if absent)."
      ],
      watch: [type: :boolean, doc: "Run the inner lane on every saved change until interrupted."],
      page: [type: :pos_integer, default: 1, doc: "Page of survivors to show."],
      per_page: [type: :pos_integer, default: 20, doc: "Survivors per page."],
      output: [type: :string, value: "PATH", doc: "Also write the document to PATH."],
      strict_ignores: [type: :boolean, doc: "Ignore-comment warnings become exit 2."],
      server: [type: :boolean, default: true, doc: "Never attach to a running server."]
    ],
    aliases: [],
    positional: {0, :infinity},
    exclusive: [[:changed, :since, :full, :files], [:dry_run, :watch]]
  ]

  @moduledoc """
  Runs mutation testing and gates on the result.

      mix juggernaut [--changed | --since REF | --full | --files PATH...] [options]

  With no scope flag, mutates every function in the files changed against `base`
  (`.juggernaut.exs`, default `main`; `JUGGERNAUT_BASE` overrides). Files may also be
  given as positional arguments.

  ## Examples

      mix juggernaut                                  # gate lane, files changed vs base
      mix juggernaut --lane inner --format agent      # advisory, changed functions, agent JSON
      mix juggernaut --files lib/my_app/policy.ex --stream
      mix juggernaut --lane release --full --format markdown --output cover/mutation.md
      mix juggernaut --dry-run --full                 # mutant inventory only

  ## Options

  #{Juggernaut.CLI.Options.docs(@cli)}

  ## Exit codes

    * 0 - the gate passed
    * 1 - the gate failed or is incomplete (survivors over a threshold, mutants left unrun)
    * 2 - usage or configuration error; nothing was scored
    * 3 - infrastructure or harness error; never a verdict
  """

  @impl Mix.Task
  def run(argv), do: CLI.main(__MODULE__, argv)

  @impl Juggernaut.CLI.Task
  def cli, do: @cli

  @impl Juggernaut.CLI.Task
  def execute(opts, args, ctx) do
    with {:ok, _scope} <- scope(opts, args),
         {:ok, config} <- Config.load(ctx.root, ctx.env),
         :ok <- Config.check_env(config, ctx.env) do
      CLI.unavailable(__MODULE__, slice(opts))
    end
  end

  @doc """
  The scope asked for: `%{kind: :changed | :since | :full | :files, ref: ref | nil,
  files: [path]}`. Positional files join `--files` and cannot be combined with another
  scope flag. The `:changed` ref is filled from the config's `base` later.
  """
  @spec scope(keyword(), [String.t()]) :: {:ok, Juggernaut.Run.scope()} | {:error, Error.t()}
  def scope(opts, args) do
    files = Keyword.get(opts, :files, []) ++ args
    other = Enum.find([:changed, :since, :full], &opts[&1])

    cond do
      files != [] and other -> {:error, Error.usage("files cannot be combined with --#{other}")}
      files != [] -> {:ok, %{kind: :files, ref: nil, files: files}}
      opts[:full] -> {:ok, %{kind: :full, ref: nil, files: []}}
      opts[:since] -> {:ok, %{kind: :since, ref: opts[:since], files: []}}
      true -> {:ok, %{kind: :changed, ref: nil, files: []}}
    end
  end

  defp slice(opts) do
    cond do
      opts[:dry_run] -> "E2"
      opts[:watch] -> "S1"
      true -> "E6"
    end
  end
end
