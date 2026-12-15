defmodule Mix.Tasks.Juggernaut do
  @shortdoc "Runs mutation testing on changed code (or --full) and gates on the score"

  use Mix.Task

  alias Juggernaut.CLI
  alias Juggernaut.CLI.Inputs
  alias Juggernaut.CLI.RunOutput
  alias Juggernaut.Config
  alias Juggernaut.Engine
  alias Juggernaut.Engine.Checkout
  alias Juggernaut.Error
  alias Juggernaut.Plan
  alias Juggernaut.Server
  alias Juggernaut.Server.Client
  alias Juggernaut.Store
  alias Juggernaut.Store.History
  alias Juggernaut.View.DryRun
  alias Juggernaut.Watch

  @behaviour Juggernaut.CLI.Task

  @cli [
    options: [
      changed: [
        type: :boolean,
        doc:
          "Every function in files changed vs the merge base of `base` and HEAD, and the " <>
            "functions the test files changed since then covered; the core too when test " <>
            "support, the config, `mix.exs`, `mix.lock`, `.juggernaut.exs` or `.gates.exs` " <>
            "changed " <>
            "(the default)."
      ],
      since: [
        type: :string,
        value: "REF",
        doc: "Only function clauses changed since REF (with `--files`, in those files only)."
      ],
      full: [type: :boolean, doc: "Every file under `paths`."],
      core: [
        type: :boolean,
        doc:
          "Also every file the `core` of `.juggernaut.exs` names, whole (only the core " <>
            "modules of a file that holds others); combines with any scope."
      ],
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
      stream: [
        type: :boolean,
        doc:
          "NDJSON events on stdout as they happen; with `--format agent` the last line is the report."
      ],
      fail_fast: [
        type: :boolean,
        doc: "Stop at the first mutant that fails a threshold (inner: on)."
      ],
      max_mutants: [type: :pos_integer, doc: "Run at most N mutants; the rest are pending."],
      budget: [type: :duration, doc: "Stop dispatching after this long (90s, 5m, 1h)."],
      workers: [type: :pos_integer, doc: "Pool size for this run."],
      cache: [
        type: :boolean,
        default: true,
        doc:
          "Do not read or write the result cache. The release lane never does, so there " <>
            "it changes nothing."
      ],
      dry_run: [
        type: :boolean,
        doc:
          "List the planned mutants and an estimate of the run's time; run nothing. The " <>
            "estimate is a lower bound: it leaves out the boot lane when the recorded runs " <>
            "had none."
      ],
      size_ok: [
        type: :boolean,
        doc: "Run a plan of more mutants than `plan_limit` (`.juggernaut.exs`, default 5000)."
      ],
      fail_on_empty: [
        type: :boolean,
        doc:
          "Fail (exit 1) a run that measured nothing: no mutant scored, a core file planned " <>
            "whole that scored none, or a changed or since scope that compared HEAD with itself (its base is HEAD and " <>
            "nothing is uncommitted). Off by " <>
            "default in every lane; add it to a release run that must test something."
      ],
      seed: [
        type: :non_neg_integer,
        doc: "ExUnit seed for every job (random and recorded if absent)."
      ],
      page: [type: :pos_integer, default: 1, doc: "Page of survivors to show."],
      per_page: [type: :pos_integer, default: 20, doc: "Survivors per page."],
      output: [
        type: :string,
        value: "PATH",
        doc:
          "Also write the document to PATH (the error, when the run ends in one). A file " <>
            "there is emptied first, unless git tracks it, so an empty one, or none, after a " <>
            "run means that it left no result: not a pass."
      ],
      strict_ignores: [type: :boolean, doc: "Ignore-comment warnings become exit 2."],
      require_index: [
        type: :boolean,
        doc:
          "A changed test file that existed at the base and of which no `--full` run " <>
            "probed any content but the current one is exit 2, not followed by name; " <>
            "`--no-require-index` turns `require_index` in `.juggernaut.exs` off for one run."
      ],
      watch: [
        type: :boolean,
        doc:
          "Start or attach to the server and run every saved change, in the inner lane " <>
            "when no `--lane` is given."
      ],
      server: [
        type: :boolean,
        default: true,
        doc:
          "Never attach to a running server (`--no-server`); refused (exit 3) while one " <>
            "runs for this checkout, so stop it first."
      ],
      force_unlock: [
        type: :boolean,
        doc:
          "Remove the checkout lock first, whoever holds it: for a run whose container was " <>
            "removed before its lock went stale."
      ]
    ],
    aliases: [],
    positional: {0, :infinity},
    # `--since` with `--files` intersects the two (`scope/2`).
    exclusive: [[:changed, :since, :full], [:changed, :full, :files]]
  ]

  @moduledoc """
  Runs mutation testing and gates on the result.

      mix juggernaut [--changed | --since REF | --full | --files PATH...] [--core] [options]

  With no scope flag, mutates every function in the files changed against `base`
  (`.juggernaut.exs`, default `main`; `JUGGERNAUT_BASE` overrides), the functions the
  changed test files covered, and the core when a file that can weaken every test changed
  (test support, the config, `mix.exs`, `mix.lock`, `.juggernaut.exs`, `.gates.exs`). Files
  may also be given as positional arguments. `--since REF` with files mutates only the
  clauses of those files changed since REF. `--core` adds the decision core to any scope.

  ## Examples

      mix juggernaut                                  # gate lane, files changed vs base
      mix juggernaut --lane inner --format agent      # advisory, changed functions, agent JSON
      mix juggernaut --files lib/my_app/policy.ex   # these files, whole
      mix juggernaut --lane release --full --output cover/mutation.txt
      mix juggernaut --dry-run --full                 # mutant inventory only

  Output: `human` (live progress on stderr, survivors as they are found, then the
  summary), `agent` (one compact JSON document), `json` (the mutation-testing-elements
  report), `markdown` (for pull requests) and `github` (Actions annotations). `--stream`
  writes NDJSON events instead, ending with the agent document when `--format agent`.
  Machine formats write only their document to stdout.

  When `mix juggernaut.server` is running for this checkout the run is sent to it and
  uses its warm pool; `--no-server` is refused (exit 3) while it runs. The output and exit
  code are those of a standalone run, but for the known warm gaps on a pool reused from an
  earlier request (`mix help juggernaut.server`), whose run also writes no cache. Take every
  verdict (the gate, the release lane before a tag, `--no-cache`) from a cold run: stop the
  server first (`mix juggernaut.server --stop`), or take it from CI.
  `--watch` starts the server if none is running and runs every saved change under
  `paths`, `test_paths` and `config/` until interrupted, in the inner lane when no
  `--lane` is given.

  ## Options

  #{Juggernaut.CLI.Options.docs(@cli)}

  ## Exit codes

    * 0 - the gate passed
    * 1 - the gate failed or is incomplete (survivors over a threshold, mutants left unrun)
    * 2 - usage or configuration error; nothing was scored
    * 3 - infrastructure or harness error; never a verdict
    * 143, 131 - stopped by SIGTERM or SIGQUIT; never a verdict
  """

  @impl Mix.Task
  def run(argv), do: CLI.main(__MODULE__, argv)

  @impl Juggernaut.CLI.Task
  def cli, do: @cli

  @impl Juggernaut.CLI.Task
  def execute(opts, args, ctx) do
    cond do
      opts[:watch] -> watch(opts, ctx)
      # One that writes no document, and a server's job, whose client has cleared it.
      opts[:dry_run] || Map.has_key?(ctx, :pool) -> standalone(opts, args, ctx)
      true -> asked(opts, args, ctx)
    end
  end

  # Who asks for a run clears `--output`, before it asks: a run that then waits in a server's
  # queue may be killed there, and a job that cleared it as it started could take away the
  # document of the one before it, which that one's client is still to read.
  defp asked(opts, args, ctx) do
    with {:ok, _scope} <- scope(opts, args),
         :ok <- clear_output(opts[:output]) do
      if attach?(opts, ctx), do: attached(opts, args, ctx), else: standalone(opts, args, ctx)
    end
  end

  @doc """
  Whether this run goes to a running server: not with `--no-server`, `--dry-run` (it runs
  nothing) or inside the server itself (its jobs carry the pool).
  """
  @spec attach?(keyword(), map()) :: boolean()
  def attach?(opts, ctx),
    do: opts[:server] != false and !opts[:dry_run] and not Map.has_key?(ctx, :pool)

  defp attached(opts, args, ctx) do
    case Client.attach("run", ctx.argv, ctx) do
      {:attached, code} -> {:ok, code}
      :none -> standalone(opts, args, ctx)
      {:error, _error} = error -> error
    end
  end

  defp watch(opts, ctx) do
    with {:ok, config} <- watch_config(ctx),
         {:ok, owned} <- ensure_server(opts, ctx) do
      # The runs of a `--dry-run` write no document.
      output = if(opts[:dry_run], do: nil, else: opts[:output])
      watch_loop(ctx.argv, ctx, config, output)
      stop_owned(owned)
    end
  end

  # A server this watch started stops with it; one it attached to keeps running.
  defp stop_owned(nil), do: :ok
  defp stop_owned(server), do: Server.stop(server)

  defp ensure_server(opts, ctx) do
    case Client.request(ctx.root, "status", %{}) do
      {:ok, %{"status" => _running}} ->
        {:ok, nil}

      _none ->
        server_opts = Mix.Tasks.Juggernaut.Server.server_opts([idle_timeout: 0] ++ opts, ctx)

        with {:ok, server} <- Server.start(server_opts) do
          Mix.Tasks.Juggernaut.Server.index_warning(Server.status(server))
          {:ok, server}
        end
    end
  end

  @doc """
  The config a watch runs on: `.juggernaut.exs` loaded and its `refuse_env` checked, so a
  bad config is a usage error (exit 2) before any server is started.
  """
  @spec watch_config(map()) :: {:ok, Juggernaut.Config.t()} | {:error, Juggernaut.Error.t()}
  def watch_config(ctx) do
    with {:ok, config} <- Config.load(ctx.root, ctx.env),
         :ok <- Config.check_env(config, ctx.env),
         do: {:ok, config}
  end

  @doc """
  Watches the checkout and sends an inner-lane run of what changed to the server after
  every settled change (`Juggernaut.Watch`), until interrupted. `argv` is the watching
  command line: its other flags are kept, `--watch` is dropped and `--lane inner` added
  unless a lane is given. `config` gives the watched directories (`watch_config/1`).
  `output` is the `--output` path that each run writes, cleared before it
  (`clear_output/1`), or `nil` when they write none.
  `ctx.watch_opts` passes `Juggernaut.Watch.loop/3` options (tests).
  """
  @spec watch_loop([String.t()], map(), Juggernaut.Config.t(), Path.t() | nil) :: :ok
  def watch_loop(argv, ctx, config, output \\ nil) do
    dirs = Watch.dirs(config)
    run_argv = watch_argv(argv)

    Mix.shell().info(
      "Watching #{Enum.join(dirs, ", ")}: mix juggernaut #{Enum.join(run_argv, " ")} on each saved change."
    )

    opts = [dirs: dirs] ++ Map.get(ctx, :watch_opts, [])

    Watch.loop(ctx.root, opts, fn changed ->
      Mix.shell().info("Changed: #{Enum.join(changed, ", ")}")
      watched_run(with :ok <- clear_output(output), do: Client.attach("run", run_argv, ctx))
    end)
  end

  # A change with no server to run it is said, never skipped silently.
  defp watched_run({:attached, _code}), do: :ok

  # A dropped connection, or an `--output` that cannot be written, ends that change's run,
  # not the watch.
  defp watched_run({:error, %Error{} = error}) do
    shell = Mix.shell()
    Enum.each(CLI.error_lines(error), &shell.error/1)
  end

  defp watched_run(:none) do
    Mix.shell().error(
      "error: no server answered for this checkout, so this change was not run " <>
        "(start one with `mix juggernaut.server`)"
    )
  end

  @doc "The run each change sends: `argv` without `--watch`, in the inner lane unless one is named."
  @spec watch_argv([String.t()]) :: [String.t()]
  def watch_argv(argv) do
    argv = Enum.reject(argv, &(&1 == "--watch"))

    if Enum.any?(argv, &String.starts_with?(&1, "--lane")),
      do: argv,
      else: ["--lane", "inner" | argv]
  end

  defp standalone(opts, args, ctx) do
    with {:ok, scope} <- scope(opts, args),
         {:ok, config} <- Config.load(ctx.root, ctx.env),
         :ok <- Config.check_env(config, ctx.env) do
      scope = lane_scope(scope, opts, config)
      config = require_index(config, opts)

      if opts[:dry_run],
        do: dry_run(opts, scope, config, ctx),
        else: run(opts, scope, config, ctx)
    end
  end

  # `--require-index` turns `require_index` on and `--no-require-index` off, whatever the
  # config says; with neither, the config decides.
  defp require_index(config, opts) do
    case opts[:require_index] do
      nil -> config
      given -> %{config | require_index: given}
    end
  end

  @doc false
  # The inner lane's default scope is the changed clauses (`--since base`), not files.
  @spec lane_scope(Juggernaut.Run.scope(), keyword(), Juggernaut.Config.t()) ::
          Juggernaut.Run.scope()
  def lane_scope(%{kind: :changed, ref: nil} = scope, opts, config) do
    if opts[:lane] == :inner and !opts[:changed],
      do: %{scope | kind: :since, ref: config.base},
      else: scope
  end

  def lane_scope(scope, _opts, _config), do: scope

  defp dry_run(opts, scope, config, ctx) do
    lane = opts[:lane]
    strict? = opts[:strict_ignores] || config.strict_ignores

    with {:ok, plan} <- Plan.resolve(config, scope, Map.get(ctx, :plan_opts, [])),
         {:ok, inventory} <- checked_inventory(plan, config, lane, strict?) do
      history = History.read(Store.root(ctx.root)).records
      size = DryRun.size(inventory, config.plan_limit, history)
      input = %{lane: lane, scope: plan.scope, inventory: inventory, size: size}
      DryRun.print(input, opts[:format])
    end
  end

  # A plan the ignore check refuses prints no document, so what widened it goes to stderr
  # first: the error alone would not say why core files are in a changed scope (HOL-212).
  defp checked_inventory(plan, config, lane, strict?) do
    with {:ok, inventory} <- Plan.inventory(plan, config, lane),
         :ok <- Engine.check_ignores(inventory, strict?) do
      {:ok, inventory}
    else
      error ->
        Enum.each(plan.warnings, &Mix.shell().error("warning: " <> &1.message))
        error
    end
  end

  defp run(opts, scope, config, ctx) do
    format = opts[:format]

    with :ok <- check_stream(format, opts[:stream]) do
      {:ok, sink} = Agent.start_link(fn -> new_output(format, opts, config, ctx) end)
      # juggernaut:ignore[map_keyword] request/4 never puts :on_event, so put and put_new are one
      request = opts |> request(scope, config, ctx) |> Map.put(:on_event, &event(sink, &1, ctx))

      try do
        with {:ok, run} <- Engine.run(request),
             output = Agent.get(sink, & &1.output),
             # The file first: when it fails, stdout carries only the error document.
             :ok <- write_output(opts[:output], fn -> RunOutput.document(output, run) end) do
          write(ctx, {:stdout, RunOutput.final(output, run)})
          {:ok, run.summary.exit_code}
        end
      after
        Agent.stop(sink)
      end
    end
  end

  @doc """
  The `Juggernaut.Engine.run/1` request of the parsed options `opts` (`CLI.run/3` has
  filled their defaults) in `ctx`, less its `:on_event`. An option not given is `nil`,
  which the engine reads as not given (`--fail-fast` then follows the lane).
  """
  @spec request(keyword(), Juggernaut.Run.scope(), Juggernaut.Config.t(), map()) :: map()
  def request(opts, scope, config, ctx) do
    put_pool(
      %{
        root: ctx.root,
        env: ctx.env,
        config: config,
        lane: opts[:lane],
        scope: scope,
        argv: ctx.argv,
        seed: opts[:seed],
        workers: opts[:workers],
        max_mutants: opts[:max_mutants],
        budget_ms: opts[:budget],
        fail_fast: opts[:fail_fast],
        strict_ignores: opts[:strict_ignores],
        cache: opts[:cache],
        plan_opts: ctx[:plan_opts],
        deps_path: Map.get_lazy(ctx, :deps_path, &Mix.Project.deps_path/0),
        path_deps: Map.get_lazy(ctx, :path_deps, &path_deps/0),
        worker_opts: ctx[:worker_opts],
        verify?: ctx[:verify?],
        force_unlock: opts[:force_unlock],
        size_ok: opts[:size_ok],
        fail_on_empty: opts[:fail_on_empty]
      },
      ctx
    )
    |> moved_index(ctx)
  end

  # A coverage index the warm server moved aside as it started, for its run to tell
  # (HOL-320), and what to call once it has: the server passes both in `ctx` until then.
  defp moved_index(request, %{index_moved_aside: index} = ctx) when is_binary(index),
    do: Map.merge(request, Map.take(ctx, [:index_moved_aside, :index_told]))

  defp moved_index(request, _ctx), do: request

  @doc """
  Writes an error the run ended with to `--output` in the requested format
  (`Juggernaut.CLI.error_output/2`), replacing what an earlier run left there, so a caller
  that reads the file rather than stdout or stderr sees why. An error about the
  `--output` path itself is not written again; a second failure to write is a warning on
  stderr, after the error.
  """
  @impl Juggernaut.CLI.Task
  def report_error(opts, %Error{} = error) do
    path = opts[:output]
    render = fn -> CLI.error_output(error, opts[:format]) end

    with false <- is_nil(path) or error.details[:path] == path,
         {:error, failed} <- write_output(path, render) do
      Mix.shell().error("warning: " <> failed.message)
    else
      _written_or_none -> :ok
    end
  end

  @doc """
  Empties the `--output` document an earlier run left, before this run is asked for: a run
  that is killed writes none, and the old one must not be read as its result. It is never
  deleted, so its owner, mode and hard links stay. Only a regular file is emptied: none is
  created, and a directory, a device, a pipe or a symlink is left as it is. So is a file
  that git tracks, as the change would make a clean checkout look edited, to the result
  cache and to `--fail-on-empty`. One that cannot be emptied is the infrastructure error of
  `write_output/2`.
  """
  @spec clear_output(Path.t() | nil) :: :ok | {:error, Error.t()}
  def clear_output(nil), do: :ok

  def clear_output(path) do
    with {:ok, %{type: :regular}} <- File.lstat(path),
         false <- tracked?(path),
         {:error, reason} <- File.write(path, "") do
      {:error, unwritable(path, reason)}
    else
      _emptied_or_kept -> :ok
    end
  end

  # Git sets these for a hook, GIT_DIR in a linked worktree only. With it, git would take the
  # directory it is asked in for the top of the work tree.
  @no_git_env [{"GIT_DIR", nil}, {"GIT_WORK_TREE", nil}, {"GIT_INDEX_FILE", nil}]

  # Asked in the file's own directory, which may be another repository's than the project's
  # and alone decides which one. Without git, or outside a repository, nothing is tracked.
  defp tracked?(path) do
    args = ["--literal-pathspecs", "ls-files", "--error-unmatch", "--", Path.basename(path)]
    match?({:ok, _listed}, Checkout.quiet(args, Path.dirname(path), @no_git_env))
  end

  @doc """
  Writes the `--output` document (rendered by `render` only when there is a path), or
  returns the infrastructure error (exit 3) naming the path it could not write.
  """
  @spec write_output(Path.t() | nil, (-> iodata())) :: :ok | {:error, Error.t()}
  def write_output(nil, _render), do: :ok

  def write_output(path, render) do
    case File.write(path, render.()) do
      :ok ->
        :ok

      {:error, reason} ->
        {:error, unwritable(path, reason)}
    end
  end

  defp unwritable(path, reason) do
    Error.infrastructure("cannot write #{path}: #{:file.format_error(reason)}", %{
      category: "filesystem",
      retry: false,
      path: path
    })
  end

  @doc """
  The directories of the project's path dependencies (`path:` in `mix.exs`), from each
  dependency's SCM (`scms`) and directory (`paths`); by default those of the current Mix
  project. Juggernaut itself is left out: its code is in the config fingerprint
  (`Juggernaut.code_id/0`), so a change to it drops the cache anyway.
  """
  @spec path_deps(%{atom() => module()}, %{atom() => Path.t()}) :: [Path.t()]
  def path_deps(scms \\ Mix.Project.deps_scms(), paths \\ Mix.Project.deps_paths()),
    do: for({app, Mix.SCM.Path} <- scms, app != :juggernaut, do: Map.fetch!(paths, app))

  @doc false
  @spec put_pool(map(), map()) :: map()
  def put_pool(request, %{pool: pool}), do: Map.merge(request, %{pool: pool, lock?: false})
  def put_pool(request, _ctx), do: request

  @doc """
  `:ok`, or the usage error for `--stream` with a format other than `human` or `agent`:
  the stream is the document then, and only the agent document can end it.
  """
  @spec check_stream(atom(), boolean() | nil) :: :ok | {:error, Error.t()}
  def check_stream(format, true) when format not in [:human, :agent],
    do: {:error, Error.usage("--stream combines only with --format human or agent")}

  def check_stream(_format, _stream), do: :ok

  defp new_output(format, opts, config, ctx) do
    view_opts =
      Keyword.take(opts, [:page, :per_page]) ++
        [
          timeouts: config.timeouts,
          thresholds: config.thresholds,
          test_files: Inputs.test_files(ctx.root, config.test_paths),
          ansi: Map.get(ctx, :ansi, false) and format == :human
        ]

    tty? = Map.get(ctx, :tty, false) and not Map.has_key?(ctx, :progress)
    output = RunOutput.new(format, [stream: opts[:stream] == true, tty: tty?] ++ view_opts)
    %{output: output, t0: System.monotonic_time(:millisecond)}
  end

  # Each run event: its writes, in order. The plan names the files, so their sources are
  # read then, for the excerpts of survivors shown as they are found.
  defp event(sink, event, ctx) do
    writes =
      Agent.get_and_update(sink, fn %{output: output, t0: t0} = state ->
        output = with_sources(output, event, ctx.root)
        t_ms = System.monotonic_time(:millisecond) - t0
        {writes, output} = RunOutput.handle(output, event, t_ms)
        {writes, %{state | output: output}}
      end)

    Enum.each(writes, &write(ctx, &1))
  end

  defp with_sources(output, {:plan, %{by_file: by_file}}, root) do
    sources =
      for {file, _count} <- by_file,
          {:ok, text} <- [File.read(Path.join(root, file))],
          into: %{},
          do: {file, text}

    RunOutput.put_options(output, sources: sources)
  end

  defp with_sources(output, _event, _root), do: output

  @doc """
  Writes one piece of a run's output: stdout through the Mix shell; stderr line by line to
  `ctx.progress` when given, else to stderr as it is (the live progress line redraws).
  """
  @spec write(map(), {:stdout | :stderr, iodata()}) :: :ok
  def write(ctx, {device, iodata}) do
    case {device, IO.iodata_to_binary(iodata)} do
      {_device, ""} -> :ok
      {:stdout, text} -> Mix.shell().info(String.trim_trailing(text, "\n"))
      {:stderr, text} -> stderr(ctx, text)
    end
  end

  defp stderr(%{progress: progress}, text) do
    text |> String.split("\n", trim: true) |> Enum.each(progress)
  end

  defp stderr(_ctx, text), do: IO.write(:stderr, text)

  @doc """
  The scope asked for: `%{kind: :changed | :since | :full | :files, ref: ref | nil,
  files: [path], core: boolean}`. Positional files join `--files`; with `--since` they
  narrow it to the changed clauses of those files, and they cannot be combined with
  `--changed` or `--full`. The `:changed` ref is filled from the config's `base` later.
  `core` (`--core`) adds the configured core to any of them.
  """
  @spec scope(keyword(), [String.t()]) :: {:ok, Juggernaut.Run.scope()} | {:error, Error.t()}
  def scope(opts, args) do
    files = Keyword.get(opts, :files, []) ++ args
    other = Enum.find([:changed, :full], &opts[&1])
    core = opts[:core] == true

    cond do
      files != [] and other ->
        {:error, Error.usage("files cannot be combined with --#{other}")}

      opts[:since] ->
        {:ok, %{kind: :since, ref: opts[:since], files: files, core: core}}

      files != [] ->
        {:ok, %{kind: :files, ref: nil, files: files, core: core}}

      opts[:full] ->
        {:ok, %{kind: :full, ref: nil, files: [], core: core}}

      true ->
        {:ok, %{kind: :changed, ref: nil, files: [], core: core}}
    end
  end
end
