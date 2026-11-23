defmodule Juggernaut.Store.Layout do
  @moduledoc """
  The layout of `_build/juggernaut/` and its version (`DESIGN.md` §7).

  `ensure/1` creates the directory and its `LAYOUT` file. A directory with another
  layout version (or with content but no `LAYOUT`) is moved aside to a sibling
  `juggernaut-old-<UTC timestamp>` and a fresh one is started; old data is never read
  with the wrong layout and never deleted.
  """

  @version "1"

  @doc "The layout version this Juggernaut writes."
  @spec version() :: String.t()
  def version, do: @version

  @doc """
  Makes `root` a store of the current layout: `{:ok, :created}`, `{:ok, :current}`, or
  `{:ok, {:moved, old_path}}` when an incompatible store was moved aside.
  """
  @spec ensure(Path.t(), DateTime.t()) ::
          {:ok, :created | :current | {:moved, Path.t()}} | {:error, File.posix()}
  def ensure(root, now \\ DateTime.utc_now()) do
    case current_version(root) do
      @version -> {:ok, :current}
      :absent -> create(root, :created)
      _other -> move_aside(root, now)
    end
  end

  defp current_version(root) do
    case File.read(layout_file(root)) do
      {:ok, contents} -> String.trim(contents)
      {:error, _} -> if empty_or_missing?(root), do: :absent, else: :unknown
    end
  end

  defp empty_or_missing?(root), do: File.ls(root) in [{:ok, []}, {:error, :enoent}]

  defp create(root, outcome) do
    with :ok <- File.mkdir_p(root),
         :ok <- Juggernaut.Store.write_atomic(layout_file(root), @version <> "\n") do
      {:ok, outcome}
    end
  end

  defp move_aside(root, now) do
    old = "#{root}-old-#{Calendar.strftime(now, "%Y%m%dT%H%M%SZ")}"

    with :ok <- File.rename(root, old),
         {:ok, _} <- create(root, :created) do
      {:ok, {:moved, old}}
    end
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

  @doc "`cache/results.json`: the per-mutant result cache."
  @spec cache_file(Path.t()) :: Path.t()
  def cache_file(root), do: Path.join([root, "cache", "results.json"])

  @doc "`sandbox/`: the persistent project mirror."
  @spec sandbox_dir(Path.t()) :: Path.t()
  def sandbox_dir(root), do: Path.join(root, "sandbox")

  @doc "`server/`: the warm server's address and token."
  @spec server_dir(Path.t()) :: Path.t()
  def server_dir(root), do: Path.join(root, "server")
end
