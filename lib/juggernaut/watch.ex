defmodule Juggernaut.Watch do
  @moduledoc """
  `--watch` (design notes §12): polls the modification times and sizes of the files under
  `paths`, `test_paths` and `config/` every 500 ms (no file-system dependency), waits until
  a change has been still for 300 ms, then asks the server for an inner-lane run of what
  changed (`mix juggernaut --lane inner`: the clauses changed since `base`, uncommitted
  work included).

  `snapshot/2` and `changes/2` are pure over the file system's answers; `loop/2` drives
  them until interrupted (or, for tests, `:runs` runs).
  """

  @poll_ms 500
  @debounce_ms 300

  @typedoc "Path to `{mtime, size}`."
  @type snapshot :: %{String.t() => {integer(), non_neg_integer()}}

  @doc "The files under `dirs` (relative to `root`, missing ones skipped) and their stamps."
  @spec snapshot(Path.t(), [String.t()]) :: snapshot()
  def snapshot(root, dirs) do
    for dir <- dirs,
        path <- Path.wildcard(Path.join([root, dir, "**", "*"])),
        {:ok, %File.Stat{type: :regular, mtime: mtime, size: size}} <-
          [File.stat(path, time: :posix)],
        into: %{},
        do: {Path.relative_to(path, root), {mtime, size}}
  end

  @doc "The files added, changed or removed between two snapshots, sorted."
  @spec changes(snapshot(), snapshot()) :: [String.t()]
  def changes(old, new) do
    changed = for {path, stamp} <- new, Map.get(old, path) != stamp, do: path
    removed = for {path, _stamp} <- old, not Map.has_key?(new, path), do: path
    Enum.sort(changed ++ removed)
  end

  @doc "The directories a watch covers for `config`."
  @spec dirs(%{
          required(:paths) => [String.t()],
          required(:test_paths) => :project | [String.t()],
          optional(atom()) => term()
        }) :: [String.t()]
  def dirs(config) do
    tests = if config.test_paths == :project, do: ["test"], else: config.test_paths
    Enum.uniq(config.paths ++ tests ++ ["config"])
  end

  @doc """
  Watches `root`: on each settled change calls `on_change` with the changed files.
  Options: `:dirs` (required), `:runs` (stop after this many, default never),
  `:poll_ms` (500), `:debounce_ms` (300), `:notify` (called with the snapshot once
  watching has begun, for tests). Returns `:ok` after `:runs` changes.
  """
  @spec loop(Path.t(), keyword(), ([String.t()] -> term())) :: :ok
  def loop(root, opts, on_change) do
    dirs = Keyword.fetch!(opts, :dirs)
    first = snapshot(root, dirs)
    Keyword.get(opts, :notify, fn _snapshot -> :ok end).(first)
    watch(root, dirs, first, Map.new(opts), on_change, 0)
  end

  defp watch(_root, _dirs, _snapshot, %{runs: runs}, _on_change, runs), do: :ok

  defp watch(root, dirs, previous, opts, on_change, done) do
    Process.sleep(Map.get(opts, :poll_ms, @poll_ms))
    current = snapshot(root, dirs)

    case changes(previous, current) do
      [] ->
        watch(root, dirs, current, opts, on_change, done)

      _changed ->
        settled = settle(root, dirs, current, Map.get(opts, :debounce_ms, @debounce_ms))
        on_change.(changes(previous, settled))
        watch(root, dirs, settled, opts, on_change, done + 1)
    end
  end

  # Waits until a snapshot stays the same for `ms` (an editor saving in steps).
  defp settle(root, dirs, snapshot, ms) do
    Process.sleep(ms)
    again = snapshot(root, dirs)
    if again == snapshot, do: again, else: settle(root, dirs, again, ms)
  end
end
