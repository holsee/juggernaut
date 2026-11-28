defmodule Juggernaut.Plan do
  @moduledoc """
  Resolves a run's scope to files and lines, and turns them into the run's mutants
  (design notes §3, §10.1 steps 2-3).

  Scopes:

    * `:full` - every `.ex` file under `paths`, less `exclude`;
    * `:files` - the named files or globs, whole (`exclude` does not apply to files
      named on purpose); a name that matches nothing is a usage error;
    * `:changed` - every `.ex` file under `paths` changed since the merge base of `base`
      (or the given ref) and `HEAD`, committed or not, plus untracked files, whole;
    * `:since` - only the function clauses whose lines changed since the merge base of
      the ref and `HEAD` (`git diff -U0`, `Juggernaut.Plan.Hunks`), plus untracked files
      whole.

  A scope that needs git fails with a usage error when git cannot answer (exit 2).
  """

  alias Juggernaut.Config
  alias Juggernaut.Error
  alias Juggernaut.Mutator
  alias Juggernaut.Operators.Catalog
  alias Juggernaut.Plan.Git
  alias Juggernaut.Plan.Glob
  alias Juggernaut.Plan.Hunks
  alias Juggernaut.Routing

  @type file_plan :: %{path: String.t(), lines: :all | MapSet.t(pos_integer())}
  @type t :: %{scope: Juggernaut.Run.scope(), files: [file_plan()]}

  @type inventory :: %{
          mutants: [Juggernaut.Mutant.t()],
          files: [%{path: String.t(), compile_time: non_neg_integer()}],
          errors: [map()],
          warnings: [map()]
        }

  @doc """
  The files and lines `scope` covers. `opts`: `:git`, the git runner (default
  `Juggernaut.Plan.Git.run/2`).
  """
  @spec resolve(Config.t(), Juggernaut.Run.scope(), keyword()) :: {:ok, t()} | {:error, Error.t()}
  def resolve(%Config{} = config, scope, opts \\ []) do
    git = Keyword.get(opts, :git, &Git.run/2)

    with {:ok, files, scope} <- files(scope, config, git) do
      {:ok, %{scope: scope, files: Enum.sort_by(files, & &1.path)}}
    end
  end

  defp files(%{kind: :full} = scope, config, _git), do: {:ok, whole(sources(config)), scope}
  defp files(%{kind: :files} = scope, config, _git), do: named(scope, config)
  defp files(%{kind: :changed} = scope, config, git), do: changed(scope, config, git)
  defp files(%{kind: :since} = scope, config, git), do: since(scope, config, git)

  defp whole(paths), do: Enum.map(paths, &%{path: &1, lines: :all})

  defp named(%{files: names} = scope, config) do
    Enum.reduce_while(names, {:ok, [], scope}, fn name, {:ok, acc, scope} ->
      case expand(config.root, name) do
        [] ->
          {:halt, {:error, Error.usage("no source file matches #{inspect(name)}", %{file: name})}}

        paths ->
          {:cont, {:ok, Enum.uniq(acc ++ whole(paths)), scope}}
      end
    end)
  end

  defp changed(scope, config, git) do
    ref = scope.ref || config.base

    with {:ok, base} <- Git.merge_base(git, config.root, ref),
         {:ok, changed} <- Git.changed_files(git, config.root, base),
         {:ok, untracked} <- Git.untracked(git, config.root) do
      paths = (changed ++ untracked) |> Enum.uniq() |> Enum.filter(&in_scope?(&1, config))
      {:ok, whole(paths), %{scope | ref: ref}}
    end
  end

  defp since(scope, config, git) do
    with {:ok, base} <- Git.merge_base(git, config.root, scope.ref || config.base),
         {:ok, diff} <- Git.diff(git, config.root, base, config.paths),
         {:ok, untracked} <- Git.untracked(git, config.root) do
      new = for path <- untracked, in_scope?(path, config), do: %{path: path, lines: :all}

      changed =
        for {path, lines} <- Hunks.parse(diff),
            MapSet.size(lines) > 0,
            in_scope?(path, config),
            path not in untracked,
            do: %{path: path, lines: lines}

      {:ok, new ++ changed, scope}
    end
  end

  defp sources(config) do
    config.paths
    |> Enum.flat_map(&Path.wildcard(Path.join([config.root, &1, "**", "*.ex"])))
    |> Enum.map(&Path.relative_to(&1, config.root))
    |> Enum.reject(&excluded?(&1, config))
    |> Enum.uniq()
  end

  defp expand(root, name) do
    root
    |> Path.join(name)
    |> Path.wildcard()
    |> Enum.filter(&(Path.extname(&1) == ".ex" and File.regular?(&1)))
    |> Enum.map(&Path.relative_to(&1, root))
  end

  defp in_scope?(path, config) do
    Path.extname(path) == ".ex" and Enum.any?(config.paths, &Glob.match?(&1, path)) and
      not excluded?(path, config) and File.regular?(Path.join(config.root, path))
  end

  defp excluded?(path, config), do: Enum.any?(config.exclude, &Glob.match?(&1, path))

  @doc """
  Whether a mutant of `module` in `file` is core: `core` holds file globs and module
  patterns (`MyApp.Core`, `"MyApp.Core.*"`).
  """
  @spec core?([String.t() | module()], String.t(), module() | nil) :: boolean()
  def core?(patterns, file, module) do
    Enum.any?(patterns, fn
      pattern when is_atom(pattern) ->
        pattern == module

      pattern ->
        if module_pattern?(pattern),
          do: module_match?(pattern, module),
          else: Glob.match?(pattern, file)
    end)
  end

  defp module_pattern?(pattern), do: Regex.match?(~r/\A[A-Z][A-Za-z0-9_.]*(\.\*)?\z/, pattern)

  defp module_match?(_pattern, nil), do: false

  defp module_match?(pattern, module) do
    name = inspect(module)

    case String.split(pattern, ".*") do
      [prefix, ""] -> String.starts_with?(name, prefix <> ".")
      [exact] -> name == exact
    end
  end

  @doc """
  The mutants of `plan` under `config` in `lane`, with short ids, plus each file's
  compile-time site count and the ignore errors and warnings. A file that does not
  parse is a usage error. In a full scan, a raw or skip route that matched no call is a
  warning.
  """
  @spec inventory(t(), Config.t(), :inner | :gate | :release) ::
          {:ok, inventory()} | {:error, Error.t()}
  def inventory(plan, %Config{} = config, lane) do
    plan.files
    |> Enum.reduce_while({:ok, []}, fn file, {:ok, acc} ->
      case mutate_file(file, config, lane) do
        {:ok, result} -> {:cont, {:ok, [result | acc]}}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
    |> case do
      {:ok, results} -> {:ok, collect(Enum.reverse(results), plan, config)}
      error -> error
    end
  end

  defp mutate_file(%{path: path, lines: lines}, config, lane) do
    # Arid reductions never apply to core code, whether core names files or modules.
    arid = if lane == :inner, do: &(not core?(config.core, path, &1)), else: false

    opts = %{
      families: Catalog.expand(config.operators),
      prefixes: config.ignore_prefixes,
      routing:
        Routing.new(
          [
            raw_calls: config.raw_calls,
            skip_calls: config.skip_calls,
            arid_calls: config.arid_calls
          ],
          arid
        ),
      lane: lane,
      core?: &core?(config.core, &1, &2)
    }

    with {:ok, source} <- read(config.root, path),
         {:ok, result} <- Mutator.mutate(path, source, opts) do
      {:ok, restrict(result, lines)}
    end
  end

  defp read(root, path) do
    case File.read(Path.join(root, path)) do
      {:ok, source} ->
        {:ok, source}

      {:error, reason} ->
        {:error, Error.usage("cannot read #{path}: #{:file.format_error(reason)}", %{file: path})}
    end
  end

  defp restrict(result, :all), do: result

  defp restrict(result, lines) do
    touched =
      for clause <- result.clauses, Hunks.touched?(clause.lines, lines), into: MapSet.new() do
        {clause.module, clause.function, clause.clause}
      end

    %{
      result
      | mutants:
          Enum.filter(
            result.mutants,
            &MapSet.member?(touched, {&1.module, &1.function, &1.clause})
          )
    }
  end

  defp collect(results, plan, config) do
    routes = results |> Enum.flat_map(& &1.routes) |> MapSet.new()

    unused =
      if plan.scope.kind == :full,
        do:
          for(
            entry <- config.raw_calls ++ config.skip_calls,
            not MapSet.member?(routes, entry),
            do: unused_route(entry)
          ),
        else: []

    %{
      mutants: results |> Enum.flat_map(& &1.mutants) |> Mutator.assign_ids(),
      files: Enum.map(results, &%{path: &1.file, compile_time: &1.compile_time}),
      errors: Enum.flat_map(results, & &1.errors),
      warnings: Enum.flat_map(results, & &1.warnings) ++ unused
    }
  end

  defp unused_route(entry),
    do: %{
      code: :unused_route,
      message: "route #{inspect(entry)} matched no call",
      file: nil,
      line: nil
    }
end
