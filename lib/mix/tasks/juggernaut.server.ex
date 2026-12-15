defmodule Mix.Tasks.Juggernaut.Server do
  @shortdoc "Runs the warm worker pool as a daemon that other tasks attach to"

  use Mix.Task

  alias Juggernaut.CLI
  alias Juggernaut.Error
  alias Juggernaut.Server
  alias Juggernaut.Server.Client
  alias Juggernaut.View
  alias Mix.Tasks.Juggernaut, as: RunTask

  @behaviour Juggernaut.CLI.Task

  @cli [
    options: [
      workers: [type: :pos_integer, doc: "Pool size (default from `.juggernaut.exs`)."],
      idle_timeout: [
        type: :duration,
        default: "30m",
        doc: "Stop after this long without requests; `0` means never. Not used with `--watch`."
      ],
      watch: [
        type: :boolean,
        doc:
          "Also run the inner lane on every saved change; the server then lives as long " <>
            "as the watch, with no idle timeout."
      ],
      stop: [type: :boolean, doc: "Stop the running server."],
      force_unlock: [
        type: :boolean,
        doc:
          "Remove the checkout lock first, whoever holds it: for a server or run whose " <>
            "container was removed before its lock went stale."
      ],
      status: [type: :boolean, doc: "Show the running server's address, pool and queue."]
    ],
    positional: {0, 0},
    exclusive: [[:stop, :status, :watch]]
  ]

  @moduledoc """
  Starts the single warm daemon for this checkout: one pool of test workers and a job
  queue. `mix juggernaut` and `mix juggernaut.check` attach to it when it is reachable
  (unless given `--no-server`), which skips booting workers for each run.

      mix juggernaut.server [--workers N] [--idle-timeout DURATION] [--watch]
      mix juggernaut.server --status
      mix juggernaut.server --stop

  It listens on `127.0.0.1` only and every request must carry the token in
  `_build/juggernaut/server/token` (mode 0600). It holds the checkout lock while it runs,
  so a run with `--no-server` meanwhile is refused (exit 3) rather than booting a second
  pool. Requests queue first in, first out; a client waiting behind others is told its
  position. The pool boots with the first run (that run's compile builds the sandbox the
  workers load) and is kept while the config fingerprint, `mix.exs`, `config/`, the test
  files, files under `priv/`, the data files and named documents, in-repo path dependencies
  and `cache_env` values stay the same; before each run its workers load the beams the
  run's compile changed, or boot again when a changed module ran as they started, was
  loaded from memory (`Mimic.copy/1`), or is one a test file was compiled against (a macro,
  a struct, a doctested module, docs included), when a module was added or deleted, and
  when a file a test file read as it compiled changed (a document it doctests). An edit
  that adds or removes a mutant renumbers the later files of the run, so their workers boot
  again when one of them ran as they started or a test file was compiled against it (the
  recycle says `renumbered`). A run's own `--workers` does not resize a warm pool.
  A run on a pool reused from an earlier request never writes the cache (in the gate or
  inner lane it reads it; the release lane and `--no-cache` read nothing), and in any lane its `cache_written` says `a warm run does not write the cache`: its verdict is
  for the edit loop. Before any verdict run (the gate, the release lane before a tag,
  `--no-cache`), stop the server with `--stop`, or take the verdict from CI. Known gaps,
  where a warm run gives a result a fresh one would not, include a module moved to another
  file with its code unchanged, an edit to a persisted attribute, project code that
  `config/runtime.exs` calls, and a document a `doctest_file` wildcard newly matches.
  With `--watch` it also runs the inner lane on every saved change and lives as long as the
  watch (the idle timeout is off). It stops after `--idle-timeout` without requests (not
  with `--watch`), on `--stop`, or on Ctrl-C.

  ## Options

  #{Juggernaut.CLI.Options.docs(@cli)}

  ## Exit codes

    * 0 - stopped cleanly
    * 2 - a server is already running (its address is printed), or a usage error
    * 3 - the server could not start (the checkout lock is held, or it cannot listen)
    * 143, 131 - stopped by SIGTERM or SIGQUIT; a client whose run it held exits 3
  """

  @impl Mix.Task
  def run(argv), do: CLI.main(__MODULE__, argv)

  @impl Juggernaut.CLI.Task
  def cli, do: @cli

  @impl Juggernaut.CLI.Task
  def execute(opts, [], ctx) do
    cond do
      opts[:status] -> status(ctx)
      opts[:stop] -> stop(ctx)
      true -> serve(opts, ctx)
    end
  end

  defp status(ctx) do
    case Client.request(ctx.root, "status", %{}) do
      {:ok, %{"status" => status}} -> Mix.shell().info(status_text(status))
      :none -> Mix.shell().info("No server is running for this checkout.")
      {:error, error} -> {:error, error}
    end
  end

  @doc "The human line of a server's status."
  @spec status_text(map()) :: String.t()
  def status_text(status) do
    pool =
      case status["pool"] do
        nil -> "pool not booted yet (it boots with the first run)"
        %{"workers" => n} -> "pool of #{n} workers"
      end

    running =
      if status["running"], do: "running: mix juggernaut #{status["running"]}", else: "idle"

    "Server on 127.0.0.1:#{status["port"]} (os pid #{status["os_pid"]}): #{pool}, " <>
      "#{running}, #{status["queued"]} queued, #{status["jobs"]} jobs done" <>
      moved_index_text(status["index_moved_aside"])
  end

  defp moved_index_text(nil), do: ""
  defp moved_index_text(index), do: "; coverage index moved aside to #{index}"

  defp stop(ctx) do
    case Client.request(ctx.root, "stop", %{}) do
      {:ok, _frame} -> Mix.shell().info("Stopping the server.")
      :none -> Mix.shell().info("No server is running for this checkout.")
      {:error, error} -> {:error, error}
    end
  end

  defp serve(opts, ctx) do
    case Client.request(ctx.root, "status", %{}) do
      {:ok, %{"status" => status}} ->
        {:error,
         Error.usage(
           "a server is already running for this checkout on 127.0.0.1:#{status["port"]} " <>
             "(os pid #{status["os_pid"]})"
         )}

      _none ->
        start(opts, ctx)
    end
  end

  # A watch's config is loaded and checked before the server takes the checkout lock.
  defp start(opts, ctx) do
    with {:ok, watch} <- watch_config(opts[:watch], ctx),
         {:ok, server} <- Server.start(server_opts(watch_idle(opts), ctx)) do
      {:ok, %{port: port}} = Client.address(ctx.root)
      status = Server.status(server)
      takeover_warning(status)
      index_warning(status)

      Mix.shell().info(
        "Juggernaut server on 127.0.0.1:#{port}; the pool boots with the first run."
      )

      serve_until_stopped(server, ctx, watch)
    end
  end

  defp takeover_warning(%{"takeover" => message}) when is_binary(message),
    do: Mix.shell().error("warning: " <> message)

  defp takeover_warning(_status), do: :ok

  @doc """
  Warns on stderr of a coverage index lost to a store moved aside as the server of
  `status` started (HOL-320); nothing without one. `mix juggernaut.server` and a
  `--watch` that starts its own server say it.
  """
  @spec index_warning(map()) :: :ok
  def index_warning(%{"index_moved_aside" => index}) when is_binary(index),
    do: Mix.shell().error("warning: " <> View.index_moved_aside_line(index))

  def index_warning(_status), do: :ok

  defp watch_config(true, ctx), do: RunTask.watch_config(ctx)
  defp watch_config(_no_watch, _ctx), do: {:ok, nil}

  # A watch can wait longer than any idle timeout for the next save: the server it serves
  # must not stop under it.
  defp watch_idle(opts) do
    # juggernaut:ignore[map_keyword] --idle-timeout has a default, so opts always holds it
    if opts[:watch], do: Keyword.put(opts, :idle_timeout, 0), else: opts
  end

  # With --watch the server lives as long as the watch; otherwise until it stops.
  defp serve_until_stopped(server, _ctx, nil), do: await(Process.monitor(server))

  defp serve_until_stopped(server, ctx, config) do
    RunTask.watch_loop([], ctx, config)
    Server.stop(server)
  end

  @doc "Waits for the server monitored by `ref` to stop: `:ok` when it stopped normally."
  @spec await(reference()) :: :ok | {:error, Error.t()}
  def await(ref) do
    receive do
      {:DOWN, ^ref, :process, _pid, :normal} ->
        :ok

      {:DOWN, ^ref, :process, _pid, reason} ->
        {:error,
         Error.infrastructure("the server stopped: #{inspect(reason)}", %{
           category: "server",
           retry: true
         })}
    end
  end

  @doc "The `Juggernaut.Server` options of this task's flags and context."
  @spec server_opts(keyword(), map()) :: keyword()
  def server_opts(opts, ctx) do
    [
      root: ctx.root,
      env: ctx.env,
      idle_timeout_ms: opts[:idle_timeout],
      workers: opts[:workers],
      force_unlock: opts[:force_unlock] == true
    ] ++
      Enum.to_list(Map.take(ctx, [:deps_path, :worker_opts]))
  end
end
