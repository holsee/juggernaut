defmodule Juggernaut.CLI.Inputs do
  @moduledoc """
  What the analysis tasks read before they call a view (design notes §3, §11): a recorded
  run from the store, and the view options a run does not hold (the configured
  thresholds and timeout scoring, the source of the mutated files for excerpts, and the
  test files that exist for the suggested test file).

  Sources are read from the working tree as it is now, so an excerpt shows today's text
  of a file that changed after the run.
  """

  alias Juggernaut.CLI.Task
  alias Juggernaut.Config
  alias Juggernaut.Error
  alias Juggernaut.Run
  alias Juggernaut.Store
  alias Juggernaut.Store.Runs
  alias Juggernaut.Store.Unfinished
  alias Juggernaut.View

  @doc """
  Loads the run `ref` names from the project's store. When `ref` means the latest run and
  a later one left no record, that is said on stderr (`warn_unfinished/2`).
  """
  @spec load_run(Task.ctx(), Runs.ref()) :: {:ok, Run.t()} | {:error, Error.t()}
  def load_run(ctx, ref) do
    with {:ok, run, _unfinished} <- load_shown(ctx, ref), do: {:ok, run}
  end

  @doc "As `load_run/2`, with the run that left no record (`nil` without one), for a document."
  @spec load_shown(Task.ctx(), Runs.ref()) ::
          {:ok, Run.t(), Unfinished.t() | nil} | {:error, Error.t()}
  def load_shown(ctx, "latest"), do: load_shown(ctx, {:latest, 0})

  def load_shown(ctx, {:latest, _n} = ref),
    do: ctx.root |> Store.root() |> Runs.load(ref) |> shown(ctx)

  def load_shown(ctx, named) do
    with {:ok, run} <- Runs.load(Store.root(ctx.root), named), do: {:ok, run, nil}
  end

  @doc """
  Loads each run of `refs`, as `load_run/2` does, and says at most once that a later run
  left no record: naming the run that the newest `latest` ref gave (compare's two sides).
  The first ref that fails is the error.
  """
  @spec load_runs(Task.ctx(), [Runs.ref()]) :: {:ok, [Run.t()]} | {:error, Error.t()}
  def load_runs(ctx, refs) do
    root = Store.root(ctx.root)
    refs = Enum.map(refs, &latest_ref/1)
    loaded = Enum.map(refs, &Runs.load(root, &1))

    case Enum.sort(for {{:latest, n}, result} <- Enum.zip(refs, loaded), do: {n, result}) do
      [] -> nil
      [{_n, {:ok, run}} | _older] -> warn_unfinished(ctx, run.id)
      [{_n, _error} | _older] -> warn_unfinished(ctx, nil)
    end

    case Enum.find(loaded, &match?({:error, _}, &1)) do
      nil -> {:ok, Enum.map(loaded, fn {:ok, run} -> run end)}
      error -> error
    end
  end

  defp latest_ref("latest"), do: {:latest, 0}
  defp latest_ref(ref), do: ref

  @doc "The latest scored run (`Runs.load_scored/1`), with the warning of `load_run/2`."
  @spec load_scored(Task.ctx()) :: {:ok, Run.t()} | {:error, Error.t()}
  def load_scored(ctx) do
    with {:ok, run, _unfinished} <- ctx.root |> Store.root() |> Runs.load_scored() |> shown(ctx),
         do: {:ok, run}
  end

  defp shown({:ok, run}, ctx), do: {:ok, run, warn_unfinished(ctx, run.id)}

  defp shown(error, ctx) do
    warn_unfinished(ctx, nil)
    error
  end

  @doc """
  Says on stderr, in every format, that a run later than the recorded ones left no result
  (`Juggernaut.Store.Unfinished`), and that `shown` (a run id, or `nil` when there is none)
  is used instead; returns that run, `nil` without one.
  """
  @spec warn_unfinished(Task.ctx(), String.t() | nil) :: Unfinished.t() | nil
  def warn_unfinished(ctx, shown) do
    unfinished = Unfinished.latest(Store.root(ctx.root))

    if unfinished,
      do: Mix.shell().error("warning: " <> View.Unfinished.message(unfinished, shown))

    unfinished
  end

  @doc """
  View options for `run`: `extra` (page, per page, ...) plus the configuration's
  thresholds and timeout scoring, the sources of the run's files and the existing test
  files. An invalid `.juggernaut.exs` is a configuration error (exit 2).
  """
  @spec view_options(Task.ctx(), Run.t(), keyword()) ::
          {:ok, View.options()} | {:error, Error.t()}
  def view_options(ctx, %Run{} = run, extra \\ []) do
    with {:ok, config} <- Config.load(ctx.root, ctx.env) do
      {:ok,
       View.options!(
         [
           thresholds: config.thresholds,
           timeouts: timeouts(run, config),
           sources: sources(ctx.root, run),
           test_files: test_files(ctx.root, config.test_paths),
           ansi: Map.get(ctx, :ansi, false)
         ] ++ extra
       )}
    end
  end

  @doc """
  The `timeouts` setting `run` was scored with (`Summary.timeouts`), else `config`'s (a
  run recorded before the setting was kept), so a view matches the run's own gate.
  """
  @spec timeouts(Run.t(), Config.t()) :: :killed | :survived
  def timeouts(%Run{summary: %{timeouts: timeouts}}, _config) when timeouts != nil,
    do: timeouts

  def timeouts(_run, config), do: config.timeouts

  @doc "The text of each file `run` mutated that can still be read under `root`."
  @spec sources(Path.t(), Run.t()) :: %{String.t() => String.t()}
  def sources(root, %Run{mutants: mutants}) do
    mutants
    |> Enum.map(& &1.file)
    |> Enum.uniq()
    |> Enum.flat_map(fn file ->
      case File.read(Path.join(root, file)) do
        {:ok, text} -> [{file, text}]
        {:error, _} -> []
      end
    end)
    |> Map.new()
  end

  @doc """
  The `*_test.exs` files under the test paths (`:project` means the Mix project's, as
  `Juggernaut.Config.project/1` reads them), relative to `root`.
  """
  @spec test_files(Path.t(), :project | [String.t()]) :: [String.t()]
  def test_files(root, :project), do: test_files(root, Config.project(root).test_paths)

  def test_files(root, paths) do
    paths
    |> Enum.flat_map(&Path.wildcard(Path.join([root, &1, "**", "*_test.exs"])))
    |> Enum.map(&Path.relative_to(&1, root))
    |> Enum.sort()
  end

  @doc "Prints a view's document on stdout, without doubling its final newline."
  @spec print(iodata()) :: :ok
  def print(iodata) do
    iodata |> IO.iodata_to_binary() |> String.trim_trailing("\n") |> Mix.shell().info()
  end
end
