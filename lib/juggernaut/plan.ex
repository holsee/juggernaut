defmodule Juggernaut.Plan do
  @moduledoc """
  Resolves a run's scope to files and lines, and turns them into the run's mutants
  (design notes §3, §10.1 steps 2-3).

  Scopes:

    * `:full` - every `.ex` file under `paths`, less `exclude`;
    * `:files` - the named files or globs, whole (`exclude` does not apply to files
      named on purpose); a name that matches nothing is a usage error;
    * `:changed` - every `.ex` file under `paths` changed since the merge base of `base`
      (or the given ref) and `HEAD`, committed or not, plus untracked files, whole; and
      the functions that the test files changed since then covered when last probed
      (`Juggernaut.Plan.Tested`), so a weakened test is caught; and the core's files
      (`core_files/1`, less any pattern that names nothing) when a file that can weaken
      every test changed (`widens?/3`: test support, the config, `mix.exs`,
      `mix.lock`, `.juggernaut.exs` or `.gates.exs`), with a warning naming it (HOL-212);
    * `:since` - only the function clauses whose lines changed since the merge base of
      the ref and `HEAD` (`git diff -U0`, `Juggernaut.Plan.Hunks`), plus untracked files
      whole; with `files` named too, only those files (`--since REF --files PATH`:
      the two intersect).

  With `core: true` (`--core`) the files the `core` patterns name are added to any of
  these (`core_files/1`); a file both select keeps the wider selection.

  A scope that needs git fails with a usage error when git cannot answer (exit 2).
  """

  alias Juggernaut.Config
  alias Juggernaut.Coverage.Index
  alias Juggernaut.Error
  alias Juggernaut.Mutator
  alias Juggernaut.Mutator.ModuleScan
  alias Juggernaut.Operators.Catalog
  alias Juggernaut.Parallel
  alias Juggernaut.Plan.Git
  alias Juggernaut.Plan.Glob
  alias Juggernaut.Plan.Hunks
  alias Juggernaut.Plan.Tested
  alias Juggernaut.Routing
  alias Juggernaut.Store
  alias Juggernaut.Store.Layout

  @type file_plan :: %{path: String.t(), lines: :all | MapSet.t(pos_integer())}
  @type t :: %{
          required(:scope) => Juggernaut.Run.scope(),
          required(:files) => [file_plan()],
          required(:warnings) => [map()]
        }

  @type inventory :: %{
          mutants: [Juggernaut.Mutant.t()],
          files: [%{path: String.t(), compile_time: non_neg_integer()}],
          errors: [map()],
          warnings: [map()]
        }

  @doc """
  The files and lines `scope` covers. `opts`: `:git`, the git runner (default
  `Juggernaut.Plan.Git.run/2`), and `:index`, the coverage index (default: the one under
  the project's store, read only when a test file changed).
  """
  @spec resolve(Config.t(), Juggernaut.Run.scope(), keyword()) :: {:ok, t()} | {:error, Error.t()}
  def resolve(%Config{} = config, scope, opts \\ []) do
    git = Keyword.get(opts, :git, &Git.run/2)

    with {:ok, files, scope, warnings} <- planned(scope, config, git, opts),
         {:ok, files} <- with_core(files, scope, config) do
      {:ok, %{scope: scope, files: Enum.sort_by(files, & &1.path), warnings: warnings}}
    end
  end

  # The scope's files, and its warnings: only `--changed` has any (`widen/3`).
  defp planned(%{kind: :changed} = scope, config, git, opts),
    do: changed(scope, config, git, opts)

  defp planned(scope, config, git, opts) do
    with {:ok, files, scope} <- files(scope, config, git, opts), do: {:ok, files, scope, []}
  end

  # `--core` adds the core's files to whatever the scope chose; a file both name keeps
  # the wider selection.
  defp with_core(files, %{core: true}, config) do
    with {:ok, core} <- core_files(config), do: {:ok, union(files, core)}
  end

  defp with_core(files, _scope, _config), do: {:ok, files}

  defp union(left, right) do
    # juggernaut:ignore[operand_swap] grouped by path, and join_lines/2 is commutative
    (left ++ right)
    |> Enum.group_by(& &1.path, & &1.lines)
    |> Enum.map(fn {path, lines} -> %{path: path, lines: Enum.reduce(lines, &join_lines/2)} end)
  end

  defp join_lines(:all, _lines), do: :all
  defp join_lines(_lines, :all), do: :all
  defp join_lines(left, right), do: MapSet.union(left, right)

  @doc """
  The files `core` names among the `.ex` files under `paths` (less `exclude`, as for
  `--full`): a file a core glob matches, whole; a file holding a module a module pattern
  matches, whole when every module in it is core, else only the clauses of its core
  modules. An empty `core`, or a pattern that names no such file, is a usage error: a
  `--core` run that added nothing would look like a run of the core.
  """
  @spec core_files(Config.t()) :: {:ok, [file_plan()]} | {:error, Error.t()}
  def core_files(%Config{core: []}) do
    {:error,
     Error.usage(
       "--core adds the core, but `core` in .juggernaut.exs names no file or module",
       %{option: "--core"}
     )}
  end

  def core_files(%Config{} = config) do
    case core_selection(config) do
      {files, []} -> {:ok, files}
      {_files, unmatched} -> {:error, unmatched_error(unmatched)}
    end
  end

  # The files the `core` patterns name, and the patterns that name none.
  defp core_selection(config) do
    {globs, modules} = Enum.split_with(config.core, &file_pattern?/1)
    sources = sources(config)
    # Parsing every source is the slow part, and with no module pattern nothing reads it:
    # core_lines/2 finds no core module in any file. The guard saves time, not results.
    # juggernaut:ignore[conditional:false] speed only: with no module pattern the scan is unused
    scanned = if modules == [], do: [], else: Parallel.map(sources, &scan(config.root, &1))
    by_glob = for path <- sources, Enum.any?(globs, &Glob.match?(&1, path)), do: path

    by_module =
      for {path, found} <- scanned,
          path not in by_glob,
          # A nil (no core module in the file) is filtered out by the match.
          lines = core_lines(found, modules),
          do: %{path: path, lines: lines}

    # juggernaut:ignore[operand_swap] order only: union/2 groups by path, resolve/3 sorts
    {whole(by_glob) ++ by_module, unmatched(globs, modules, sources, scanned)}
  end

  # The `core` patterns that name nothing among the `.ex` files under `paths` (less
  # `exclude`): a glob that matches no such file, a module pattern that no such file
  # defines. The code such a pattern means is held to the `changed` threshold, not the core
  # one, so every run's inventory warns of them (HOL-176), as `--core` stops on them
  # (`core_files/1`). It is cheap enough for every run: a module pattern is looked for only
  # in the files whose text holds its last name (`Cart` for `Shop.Cart`, `Core` for
  # `"MyApp.Core.*"`), as no other file can define such a module.
  defp unmatched_patterns(config) do
    {globs, modules} = Enum.split_with(config.core, &file_pattern?/1)
    sources = sources(config)
    names = Enum.map(modules, &last_name/1)
    # With no module pattern, `names` is `[]`, which no text contains: nothing is scanned.
    scanned =
      for path <- sources, mentions?(config.root, path, names), do: scan(config.root, path)

    unmatched(globs, modules, sources, scanned)
  end

  defp unmatched(globs, modules, sources, scanned) do
    Enum.reject(globs, fn glob -> Enum.any?(sources, &Glob.match?(glob, &1)) end) ++
      Enum.reject(modules, &defined?(&1, scanned))
  end

  defp last_name(pattern) do
    # juggernaut:ignore[collection, string:empty] a looser name scans more files, same result
    pattern |> pattern_name() |> String.trim_trailing(".*") |> String.split(".") |> List.last()
  end

  # An unreadable file is let through: `scan/2` finds nothing in it.
  defp mentions?(root, path, names) do
    # juggernaut:ignore[return_value, convention] letting every file through scans more, same result
    with {:ok, text} <- File.read(Path.join(root, path)), do: String.contains?(text, names)
  end

  defp pattern_name(pattern) when is_atom(pattern), do: inspect(pattern)
  defp pattern_name(pattern), do: pattern

  defp defined?(pattern, scanned),
    do:
      Enum.any?(scanned, fn {_path, found} ->
        Enum.any?(found, &module_core?([pattern], &1.module))
      end)

  defp unmatched_error(patterns) do
    noun = if length(patterns) == 1, do: "pattern", else: "patterns"
    names = Enum.map(patterns, &inspect/1)

    Error.usage(
      "--core: no source file under paths (less exclude) matches the core #{noun} " <>
        Enum.join(names, ", "),
      %{option: "--core", patterns: names}
    )
  end

  defp file_pattern?(pattern), do: is_binary(pattern) and not module_pattern?(pattern)

  # Each module of the file at `path` with the lines of its clauses; none when it does
  # not parse (the inventory reports that, if the file is planned at all).
  defp scan(root, path) do
    with {:ok, source} <- File.read(Path.join(root, path)),
         {:ok, ast} <- Sourceror.parse_string(source) do
      {path, Enum.map(ModuleScan.modules(ast), &%{module: &1.module, lines: clause_lines(&1)})}
    else
      _unreadable -> {path, []}
    end
  end

  defp clause_lines(info) do
    for clause <- info.clauses,
        line <- clause.first_line..clause.last_line//1,
        into: MapSet.new(),
        do: line
  end

  # `:all` when every module of a file is core, the core modules' clause lines when some
  # are, nil when none is.
  defp core_lines(found, modules) do
    case Enum.split_with(found, &module_core?(modules, &1.module)) do
      {[], _none} -> nil
      {_core, []} -> :all
      {core, _other} -> core |> Enum.map(& &1.lines) |> Enum.reduce(MapSet.new(), &MapSet.union/2)
    end
  end

  defp files(%{kind: :full} = scope, config, _git, _opts),
    do: {:ok, whole(sources(config)), scope}

  defp files(%{kind: :files} = scope, config, _git, _opts), do: named(scope, config)
  defp files(%{kind: :since} = scope, config, git, _opts), do: since(scope, config, git)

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

  defp changed(scope, config, git, opts) do
    ref = scope.ref || config.base

    with {:ok, base} <- Git.merge_base(git, config.root, ref),
         {:ok, changed} <- Git.changed_files(git, config.root, base),
         {:ok, untracked} <- Git.untracked(git, config.root) do
      # `union/2` groups by path, so a file both changed and untracked is planned once.
      # juggernaut:ignore[operand_swap] order only: union/2 groups by path, resolve/3 sorts
      paths = Enum.filter(changed ++ untracked, &in_scope?(&1, config))
      files = union(whole(paths), tested(changed, config, opts))

      configs = config_files(config)
      # juggernaut:ignore[operand_swap] order only: widen/3 sorts the names
      widening = Enum.filter(changed ++ untracked, &widens?(&1, config, configs))
      {files, warnings} = widen(files, widening, config)

      {:ok, files, %{scope | ref: ref}, warnings}
    end
  end

  # HOL-212: a change to a file every test can depend on, outside the source and test
  # files, can weaken any test (a fake many tests rely on, a configured value, a test
  # library bumped in mix.lock), yet no changed source or test file shows it. Such a change
  # adds the core, whole: the code a weakened test must not let through. A core pattern
  # that names nothing is left out (every run warns of it), and with no core file there is
  # nothing to add, so the warning says to run `--full` instead. The warning keeps the
  # files (`by`) for the run's scope.
  defp widen(files, [], _config), do: {files, []}

  defp widen(files, widening, config) do
    # Sorted, so the warning names committed and untracked files in one order.
    by = Enum.sort(widening)

    {files, core?} =
      case core_selection(config) do
        {[], _unmatched} -> {files, false}
        {core, _unmatched} -> {union(files, core), true}
      end

    code = if core?, do: :widened_to_core, else: :not_widened
    message = widening_message(Enum.join(by, ", "), core?)
    {files, [%{code: code, message: message, file: nil, line: nil, by: by}]}
  end

  @doc """
  What a widening of the `--changed` scope says (HOL-212): `names` changed, and the core
  was added (`core?`), or there was no core file to add.
  """
  @spec widening_message(String.t(), boolean()) :: String.t()
  def widening_message(names, true),
    do:
      "#{names} changed, so the changed scope adds the core: a change to test support, " <>
        "config, mix.exs, mix.lock, .juggernaut.exs or .gates.exs can weaken any test " <>
        "without changing a source or test file"

  def widening_message(names, false),
    do:
      "#{names} changed, which can weaken any test, but `core` names no source file to add " <>
        "to the changed scope, so it tests nothing more: run --full to test such a change"

  @widening ["mix.exs", "mix.lock", ".juggernaut.exs", ".gates.exs"]

  # Whether a change to `path` (relative to the project root) can weaken every test, and
  # so widens the `--changed` scope to the core: `mix.exs`, `mix.lock`, `.juggernaut.exs`,
  # `.gates.exs`, the config Mix loads (`config_files/1`), or a file under the test paths
  # that is not a test file (`*_test.exs`), such as test support and `test_helper.exs`.
  defp widens?(path, config, configs) do
    path in @widening or config?(path, configs) or
      (not String.ends_with?(path, "_test.exs") and
         Enum.any?(Config.test_paths(config), &String.starts_with?(path, &1 <> "/")))
  end

  defp config?(path, {dir, files}), do: path in files or String.starts_with?(path, dir <> "/")

  # The config Mix loads: every file in the directory of the project's `config_path`
  # (`config/` by default, as `runtime.exs` and the per-environment files sit beside it),
  # or that file alone when it sits at the root; and the files it imports with
  # `import_config`, followed through imported files, wherever they are (a root `config_path`
  # adds no directory: no path git names starts with `./`). Only an import of
  # a literal path can be followed; one built at run time (`"#{config_env()}.exs"`) names
  # a file beside its importer, which the directory already holds. A file that is missing
  # or does not parse imports nothing. A `config_path` outside the root adds no directory
  # either, only the files under the root that it imports.
  defp config_files(config) do
    root = Path.expand(config.root)
    path = from_root(config.project.config_path, root, root)
    {Path.dirname(path), imports(root, [path], [])}
  end

  defp imports(_root, [], seen), do: seen

  defp imports(root, [path | rest], seen) do
    if path in seen do
      imports(root, rest, seen)
    else
      dir = Path.dirname(Path.expand(path, root))
      imported = for import <- imported(root, path), do: from_root(import, dir, root)
      # juggernaut:ignore[operand_swap] order only: every queued path is followed, and the
      # result is only asked what it holds
      imports(root, imported ++ rest, [path | seen])
    end
  end

  # `path` resolved against `dir` as Mix resolves a config path (`./config/config.exs`, an
  # absolute path, `../etc/shared.exs`), and named as git names it, relative to the root.
  # A path outside the root stays absolute, and no path git names matches it.
  defp from_root(path, dir, root), do: path |> Path.expand(dir) |> Path.relative_to(root)

  # The literal paths `path` imports with `import_config`.
  defp imported(root, path) do
    with {:ok, text} <- File.read(Path.expand(path, root)),
         {:ok, ast} <- Code.string_to_quoted(text) do
      {_ast, found} =
        Macro.prewalk(ast, [], fn
          {:import_config, _meta, [file]} = node, acc when is_binary(file) -> {node, [file | acc]}
          node, acc -> {node, acc}
        end)

      found
    else
      _unreadable -> []
    end
  end

  # The code the changed (edited or deleted) test files cover (`Juggernaut.Plan.Tested`).
  # The coverage index is read only when a test file changed.
  defp tested(changed, config, opts) do
    test_paths = Config.test_paths(config)

    case Tested.test_files(changed, test_paths) do
      [] ->
        []

      tests ->
        index = Keyword.get_lazy(opts, :index, fn -> read_index(config.root) end)
        Tested.files(tests, config, test_paths, index, &in_scope?(&1, config))
    end
  end

  defp read_index(root), do: root |> Store.root() |> Layout.coverage_index_file() |> Index.read()

  # With files named too (`--since REF --files PATH`), only those files, as `--files`
  # names them (`exclude` does not apply), and only their changed clauses.
  defp since(scope, config, git) do
    with {:ok, only} <- since_files(scope, config),
         {:ok, base} <- Git.merge_base(git, config.root, scope.ref || config.base),
         {:ok, diff} <- Git.diff(git, config.root, base, diff_paths(only, config)),
         {:ok, untracked} <- Git.untracked(git, config.root) do
      new = for path <- untracked, kept?(only, path, config), do: %{path: path, lines: :all}

      changed =
        for {path, lines} <- Hunks.parse(diff),
            MapSet.size(lines) > 0,
            kept?(only, path, config),
            path not in untracked,
            do: %{path: path, lines: lines}

      # juggernaut:ignore[operand_swap] order only: the two share no path, resolve/3 sorts
      {:ok, new ++ changed, scope}
    end
  end

  defp since_files(%{files: []}, _config), do: {:ok, :paths}

  defp since_files(scope, config) do
    with {:ok, files, _scope} <- named(scope, config),
         do: {:ok, MapSet.new(files, & &1.path)}
  end

  defp diff_paths(:paths, config), do: config.paths
  defp diff_paths(only, _config), do: Enum.map(only, &(":(literal)" <> &1))

  defp kept?(:paths, path, config), do: in_scope?(path, config)
  defp kept?(only, path, _config), do: MapSet.member?(only, path)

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
    Enum.any?(patterns, fn pattern ->
      if file_pattern?(pattern),
        do: Glob.match?(pattern, file),
        else: module_core?([pattern], module)
    end)
  end

  # Whether one of the module patterns `modules` (a module, or a string such as
  # "MyApp.Core.*") matches `module`: core?/3 without a file, for the scan, which has none.
  defp module_core?(modules, module) do
    Enum.any?(modules, fn
      pattern when is_atom(pattern) -> pattern == module
      pattern -> module_match?(pattern, module)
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
  warning, and in any scan so is a core pattern that names nothing (HOL-176).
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
      warnings:
        plan.warnings ++
          Enum.flat_map(results, & &1.warnings) ++ unused ++ unmatched_core_warning(config)
    }
  end

  defp unmatched_core_warning(config) do
    case unmatched_patterns(config) do
      [] ->
        []

      [pattern] ->
        [
          core_warning(
            [pattern],
            "the core pattern #{inspect(pattern)} names",
            "the code it means"
          )
        ]

      patterns ->
        names = Enum.map_join(patterns, ", ", &inspect/1)
        [core_warning(patterns, "the core patterns #{names} name", "the code they mean")]
    end
  end

  defp core_warning(patterns, subject, object),
    do: %{
      code: :unmatched_core,
      message:
        "#{subject} no source file under paths (less exclude), so #{object} is held to " <>
          "the changed threshold, not the core one",
      file: ".juggernaut.exs",
      line: nil,
      patterns: Enum.map(patterns, &pattern_name/1)
    }

  defp unused_route(entry),
    do: %{
      code: :unused_route,
      message: "route #{inspect(entry)} matched no call",
      file: nil,
      line: nil
    }
end
