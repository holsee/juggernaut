defmodule Juggernaut.Store.Layout do
  @moduledoc """
  The layout of `_build/juggernaut/` and its version (design notes §7).

  `ensure/1` creates the directory and its `LAYOUT` file. A directory with no `LAYOUT` that
  holds only directories a layout-1 store holds and can rebuild alone (`advise`, `cache`,
  `coverage`, `history`, `report`, `runs`), each a real directory it can write, one of them
  `coverage/`, holding only regular files (no links), with an index that reads (`Juggernaut.Coverage.Index.read/1`), is adopted: its
  `LAYOUT` is written and it is kept, so CI can restore the coverage index alone (HOL-320).
  A directory with another layout version (or with other content but no `LAYOUT`) is moved
  aside to a sibling
  `juggernaut-old-<UTC timestamp>` and a fresh one is started; old data is never read
  with the wrong layout and never deleted. A store moved aside within the same second as an
  earlier one gets a numbered name (`-2`, ...). Failures are infrastructure errors (exit 3).

  `ensure/2` comes first: a run calls it once, before anything else touches the store. The
  writers (`Store.Lock.acquire/3`, `Store.History.append/2`, `Store.Runs.write/2`) call
  `check/1` and refuse a root without the current `LAYOUT`, because a later `ensure/2`
  would move such a store, and everything just written into it, aside.
  """

  alias Juggernaut.Coverage.Index
  alias Juggernaut.Error
  alias Juggernaut.FileGuard

  @version "1"

  # What a store without `LAYOUT` may hold and still be adopted (`adoptable?/2`): what a run
  # writes, or rebuilds, alone. Not `sandbox/` or `sandbox_deps/`, whose manifest sits beside
  # the store and would not be restored with them, nor `server/`, which names a live server.
  @directories ~w(advise cache coverage history report runs)

  @doc "The layout version this Juggernaut writes."
  @spec version() :: String.t()
  def version, do: @version

  @doc """
  Makes `root` a store of the current layout: `{:ok, :created}`, `{:ok, :current}`,
  `{:ok, :adopted}` when a store without `LAYOUT` was kept (see the module doc), or
  `{:ok, {:moved, old_path}}` when an incompatible store was moved aside.
  """
  @spec ensure(Path.t(), DateTime.t()) ::
          {:ok, :created | :current | :adopted | {:moved, Path.t()}} | {:error, Error.t()}
  def ensure(root, now \\ DateTime.utc_now()) do
    root
    |> prepare(now)
    |> infrastructure(root)
  end

  defp prepare(root, now) do
    case current_version(root) do
      @version -> {:ok, :current}
      :absent -> create(root, :created)
      :unknown -> if adoptable?(root), do: create(root, :adopted), else: move_aside(root, now)
      _other -> move_aside(root, now)
    end
  end

  @doc """
  Whether `ensure/2` adopts `root`, a store without `LAYOUT` (see the module doc). `stat`
  reads an entry without following a link (`File.lstat/1`): a linked directory, or one this
  user cannot write, is moved aside as before, since a run could not write its index there.
  """
  @spec adoptable?(Path.t(), (Path.t() -> {:ok, File.Stat.t()} | {:error, term()})) ::
          boolean()
  def adoptable?(root, stat \\ &File.lstat/1) do
    with {:ok, entries} <- File.ls(root),
         true <- writable_dir?(stat, root),
         true <-
           Enum.all?(entries, &(&1 in @directories and writable_dir?(stat, Path.join(root, &1)))),
         {:ok, files} <- File.ls(Path.join(root, "coverage")),
         true <- Enum.all?(files, &regular?(stat, Path.join([root, "coverage", &1]))) do
      Index.read(coverage_index_file(root)) != nil
    else
      _not_a_store -> false
    end
  end

  defp writable_dir?(stat, path),
    do: match?({:ok, %File.Stat{type: :directory, access: :read_write}}, stat.(path))

  defp regular?(stat, path), do: match?({:ok, %File.Stat{type: :regular}}, stat.(path))

  @doc """
  `:ok` when `root` is a store of the current layout (`ensure/2` has run); otherwise an
  infrastructure error. The store writers check this before writing.
  """
  @spec check(Path.t()) :: :ok | {:error, Error.t()}
  def check(root) do
    case current_version(root) do
      @version ->
        :ok

      found ->
        {:error,
         Error.infrastructure(
           "#{root} is not a store of layout #{@version} (#{describe(found)}); " <>
             "Juggernaut.Store.Layout.ensure/1 prepares it",
           %{category: "filesystem", retry: false, path: root}
         )}
    end
  end

  defp describe(:absent), do: "it is missing or empty"
  defp describe(:unknown), do: "it has no LAYOUT file"
  defp describe(version), do: "it has layout #{inspect(version)}"

  defp infrastructure({:ok, _} = ok, _root), do: ok

  defp infrastructure({:error, reason}, root) do
    message = "cannot prepare #{root}: #{:file.format_error(reason)}"
    {:error, Error.infrastructure(message, %{category: "filesystem", retry: false, path: root})}
  end

  defp current_version(root) do
    case File.read(layout_file(root)) do
      {:ok, contents} -> String.trim(contents)
      {:error, _} -> if empty_or_missing?(root), do: :absent, else: :unknown
    end
  end

  defp empty_or_missing?(root), do: File.ls(root) in [{:ok, []}, {:error, :enoent}]

  defp create(root, outcome) do
    guard = [root: root, caller: "the store layout"]

    with :ok <- FileGuard.mkdir_p(root, guard),
         :ok <- Juggernaut.Store.write_atomic(layout_file(root), @version <> "\n", guard) do
      {:ok, outcome}
    end
  end

  defp move_aside(root, now) do
    old = free_name("#{root}-old-#{Calendar.strftime(now, "%Y%m%dT%H%M%SZ")}", 1)

    with :ok <- FileGuard.rename(root, old, root: Path.dirname(root), caller: "the store layout"),
         {:ok, _} <- create(root, :created) do
      {:ok, {:moved, old}}
    end
  end

  @doc """
  The coverage index a store moved aside by `ensure/2` held, by its path under the old
  store, or `nil` when the outcome moved nothing or the store held no index (HOL-320). A run
  that moved one aside warns of it, since the index is lost to it.
  """
  @spec moved_index(:created | :current | :adopted | {:moved, Path.t()}) :: Path.t() | nil
  def moved_index({:moved, old}) do
    index = coverage_index_file(old)
    if File.regular?(index), do: index
  end

  def moved_index(_outcome), do: nil

  # A store moved aside earlier in the same second keeps its name; this one gets `-2`, ...
  defp free_name(base, n) do
    name = if n == 1, do: base, else: "#{base}-#{n}"
    if File.exists?(name), do: free_name(base, n + 1), else: name
  end

  @doc "`LAYOUT`: the layout version."
  @spec layout_file(Path.t()) :: Path.t()
  def layout_file(root), do: Path.join(root, "LAYOUT")

  @doc "`lock`: the checkout lock."
  @spec lock_file(Path.t()) :: Path.t()
  def lock_file(root), do: Path.join(root, "lock")

  @doc "`history/runs.ndjson`: one summary line per finished run."
  @spec history_file(Path.t()) :: Path.t()
  def history_file(root), do: Path.join([root, "history", "runs.ndjson"])

  @doc "`runs/`: one directory per run."
  @spec runs_dir(Path.t()) :: Path.t()
  def runs_dir(root), do: Path.join(root, "runs")

  @doc "`runs/<run_id>.started`: the mark of a run not recorded yet (`Juggernaut.Store.Unfinished`)."
  @spec started_file(Path.t(), String.t()) :: Path.t()
  def started_file(root, run_id), do: run_dir(root, run_id) <> ".started"

  @doc "`runs/<run_id>/`."
  @spec run_dir(Path.t(), String.t()) :: Path.t()
  def run_dir(root, run_id), do: Path.join(runs_dir(root), run_id)

  @doc "`runs/<run_id>/run.json`: the run without mutants and results."
  @spec run_file(Path.t(), String.t()) :: Path.t()
  def run_file(root, run_id), do: Path.join(run_dir(root, run_id), "run.json")

  @doc "`runs/<run_id>/mutants.ndjson`: one `{mutant, result}` per line."
  @spec mutants_file(Path.t(), String.t()) :: Path.t()
  def mutants_file(root, run_id), do: Path.join(run_dir(root, run_id), "mutants.ndjson")

  @doc "`runs/<run_id>/events.ndjson`: the NDJSON event stream."
  @spec events_file(Path.t(), String.t()) :: Path.t()
  def events_file(root, run_id), do: Path.join(run_dir(root, run_id), "events.ndjson")

  @doc "`runs/<run_id>/mutation.json`: the mutation-testing-elements export."
  @spec mte_file(Path.t(), String.t()) :: Path.t()
  def mte_file(root, run_id), do: Path.join(run_dir(root, run_id), "mutation.json")

  @doc "`runs/<run_id>/harness.log`: worker stderr and diagnostics."
  @spec harness_log(Path.t(), String.t()) :: Path.t()
  def harness_log(root, run_id), do: Path.join(run_dir(root, run_id), "harness.log")

  @doc "`report/index.html`: the last dashboard."
  @spec report_file(Path.t()) :: Path.t()
  def report_file(root), do: Path.join([root, "report", "index.html"])

  @doc "`coverage/index.etf`: the coverage index."
  @spec coverage_index_file(Path.t()) :: Path.t()
  def coverage_index_file(root), do: Path.join([root, "coverage", "index.etf"])

  @doc "`coverage/warm.etf`: the boot info of the last runs (`Juggernaut.Coverage.Warm`)."
  @spec coverage_warm_file(Path.t()) :: Path.t()
  def coverage_warm_file(root), do: Path.join([root, "coverage", "warm.etf"])

  @doc "`cache/results/`: the per-mutant result cache, sharded by file (`Juggernaut.Cache.Shard`)."
  @spec cache_file(Path.t()) :: Path.t()
  def cache_file(root), do: Path.join([root, "cache", "results"])

  @doc "`sandbox/`: the persistent project mirror."
  @spec sandbox_dir(Path.t()) :: Path.t()
  def sandbox_dir(root), do: Path.join(root, "sandbox")

  @doc "`server/`: the warm server's address and token."
  @spec server_dir(Path.t()) :: Path.t()
  def server_dir(root), do: Path.join(root, "server")
end
