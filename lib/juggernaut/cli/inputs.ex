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
  alias Juggernaut.View

  @doc "Loads the run `ref` names from the project's store."
  @spec load_run(Task.ctx(), Runs.ref()) :: {:ok, Run.t()} | {:error, Error.t()}
  def load_run(ctx, "latest"), do: load_run(ctx, {:latest, 0})
  def load_run(ctx, ref), do: Runs.load(Store.root(ctx.root), ref)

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
