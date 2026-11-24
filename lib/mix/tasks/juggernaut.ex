defmodule Mix.Tasks.Juggernaut do
  @shortdoc "Runs mutation testing on changed code (or --full) and gates on the score"

  use Mix.Task

  alias Juggernaut.CLI
  alias Juggernaut.CLI.Options
  alias Juggernaut.Config
  alias Juggernaut.Engine
  alias Juggernaut.Error
  alias Juggernaut.Plan
  alias Juggernaut.View.Brief
  alias Juggernaut.View.DryRun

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
      format:
        Keyword.put(
          CLI.format_option([:human, :agent, :json]),
          :doc,
          "Output format. `json` is for `--dry-run` only until the run's \"json\" document " <>
            "lands; a JUGGERNAUT_FORMAT of json gives a run the human output."
        ),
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
      page: [type: :pos_integer, default: 1, doc: "Page of survivors to show."],
      per_page: [type: :pos_integer, default: 20, doc: "Survivors per page."],
      output: [type: :string, value: "PATH", doc: "Also write the document to PATH."],
      strict_ignores: [type: :boolean, doc: "Ignore-comment warnings become exit 2."],
      server: [
        type: :boolean,
        default: true,
        doc: "Never attach to a running server (there is no server yet: accepted, no effect)."
      ]
    ],
    aliases: [],
    positional: {0, :infinity},
    exclusive: [[:changed, :since, :full, :files]]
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
      mix juggernaut --files lib/my_app/policy.ex   # these files, whole
      mix juggernaut --lane release --full --output cover/mutation.txt
      mix juggernaut --dry-run --full                 # mutant inventory only

  Not yet available: `--stream`, `--watch`, `--format markdown|github` and a run's `--format
  json` document (mutation-testing-elements). They are not accepted (exit 2), so nothing
  here promises them.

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
    with {:ok, scope} <- scope(opts, args),
         {:ok, config} <- Config.load(ctx.root, ctx.env),
         :ok <- Config.check_env(config, ctx.env) do
      scope = lane_scope(scope, opts, config)

      cond do
        opts[:dry_run] -> dry_run(opts, scope, config, ctx)
        true -> run(opts, scope, config, ctx)
      end
    end
  end

  # The inner lane's default scope is the changed clauses (`--since base`), not files.
  defp lane_scope(%{kind: :changed, ref: nil} = scope, opts, config) do
    if opts[:lane] == :inner and !opts[:changed],
      do: %{kind: :since, ref: config.base, files: []},
      else: scope
  end

  defp lane_scope(scope, _opts, _config), do: scope

  defp dry_run(opts, scope, config, ctx) do
    lane = Keyword.get(opts, :lane, :gate)
    strict? = opts[:strict_ignores] || config.strict_ignores

    with {:ok, plan} <- Plan.resolve(config, scope, Map.get(ctx, :plan_opts, [])),
         {:ok, inventory} <- Plan.inventory(plan, config, lane),
         :ok <- Engine.check_ignores(inventory, strict?) do
      input = %{lane: lane, scope: plan.scope, inventory: inventory}
      DryRun.print(input, Keyword.get(opts, :format, :human))
    end
  end

  defp run(opts, scope, config, ctx) do
    with {:ok, format} <- run_format(Keyword.get(opts, :format, :human), ctx) do
      lane = Keyword.get(opts, :lane, :gate)
      print = Map.get(ctx, :progress, fn line -> IO.puts(:stderr, line) end)

      request = %{
        root: ctx.root,
        env: ctx.env,
        config: config,
        lane: lane,
        scope: scope,
        argv: Map.get(ctx, :argv, []),
        seed: opts[:seed],
        workers: opts[:workers],
        max_mutants: opts[:max_mutants],
        budget_ms: opts[:budget],
        fail_fast: Keyword.get(opts, :fail_fast, lane == :inner),
        strict_ignores: opts[:strict_ignores],
        cache: Keyword.get(opts, :cache, true),
        plan_opts: Map.get(ctx, :plan_opts, []),
        deps_path: Map.get_lazy(ctx, :deps_path, &Mix.Project.deps_path/0),
        worker_opts: Map.get(ctx, :worker_opts, []),
        on_event: &progress(&1, print)
      }

      with {:ok, run} <- Engine.run(request) do
        view_opts =
          Keyword.take(opts, [:page, :per_page]) ++
            [timeouts: config.timeouts, thresholds: config.thresholds]

        output(format, run, view_opts, opts[:output])
        {:ok, run.summary.exit_code}
      end
    end
  end

  @doc """
  The format a run prints in. A run has no `json` document yet: asked for on the command
  line it is a usage error; set by `JUGGERNAUT_FORMAT` (one setting for every task) it
  gives the human output, so the variable never stops a gate.
  """
  @spec run_format(atom(), map()) :: {:ok, :human | :agent} | {:error, Error.t()}
  def run_format(:json, ctx) do
    if Options.requested_format(Map.get(ctx, :argv, []), %{}, @cli) == :json,
      do: CLI.unavailable(__MODULE__, "V1 (--format json for a run; --dry-run has it)"),
      else: {:ok, :human}
  end

  def run_format(format, _ctx), do: {:ok, format}

  defp progress(event, print) do
    case Brief.progress(event) do
      nil -> :ok
      line -> print.(line)
    end
  end

  defp output(format, run, view_opts, path) do
    document =
      case format do
        :human -> Brief.human(run, view_opts)
        :agent -> Jason.encode!(Brief.agent(run, view_opts))
      end

    Mix.shell().info(document)
    if path, do: File.write!(path, document <> "\n")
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
end
