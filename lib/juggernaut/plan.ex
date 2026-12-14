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
      the functions that the test files changed since then were ever seen to cover
      (`Juggernaut.Plan.Tested`), so a weakened test is caught however often the gate
      runs; a changed test whose content at the base no `--full` run probed is followed by
      name too and, unless it was added since the base, kept in the scope's
      `followed_by_name`, or, under `require_index`, when
      none probed any content of it but the current one, a usage error; and the core's files
      (`core_files/1`; under `unmatched_core: :warn`, less any pattern that names nothing,
      which otherwise stops the run first) when a file that can weaken
      every test changed (`widens?/3`: test support, the config, `mix.exs`,
      `mix.lock`, `.juggernaut.exs` or `.gates.exs`), with a warning naming it (HOL-212);
    * `:since` - only the function clauses whose lines changed since the merge base of
      the ref and `HEAD` (`git diff -U0`, `Juggernaut.Plan.Hunks`), plus untracked files
      whole; with `files` named too, only those files (`--since REF --files PATH`:
      the two intersect).

  With `core: true` (`--core`) the files the `core` patterns name are added to any of
  these (`core_files/1`); a file both select keeps the wider selection.

  A scope that needs git fails with a usage error when git cannot answer (exit 2).
  A `core` pattern that names no source file is a config error in every scope, unless
  `unmatched_core: :warn` (HOL-186).
  """

  alias Juggernaut.Config
  alias Juggernaut.Config.Loader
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
  @typedoc """
  `base_is_head`: a changed or since scope compared HEAD with itself, its merge base being
  HEAD and the working tree holding no change or untracked file it looked at (HOL-185).
  `warnings`: what widened a `--changed` scope to the core, or could not (HOL-212).
  """
  @type t :: %{
          required(:scope) => Juggernaut.Run.scope(),
          required(:files) => [file_plan()],
          required(:base_is_head) => boolean(),
          required(:warnings) => [map()]
        }

  @type inventory :: %{
          mutants: [Juggernaut.Mutant.t()],
          files: [
            %{
              path: String.t(),
              compile_time: non_neg_integer(),
              directives: [Juggernaut.Ignore.Directive.t()]
            }
          ],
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

    with :ok <- check_core(config, scope),
         {:ok, files, scope, base_is_head, warnings} <- planned(scope, config, git, opts),
         {:ok, files} <- with_core(files, scope, config) do
      {:ok,
       %{
         scope: scope,
         files: Enum.sort_by(files, & &1.path),
         base_is_head: base_is_head,
         warnings: warnings
       }}
    end
  end

  # The scope's files, whether its base is HEAD, and its warnings: only `--changed` has
  # any (`widen/3`).
  defp planned(%{kind: :changed} = scope, config, git, opts),
    do: changed(scope, config, git, opts)

  defp planned(scope, config, git, opts) do
    with {:ok, files, scope, base_is_head} <- files(scope, config, git, opts),
         do: {:ok, files, scope, base_is_head, []}
  end

  # HOL-186: a core pattern that names no source file is a config error in every scope.
  # It is checked against the project's files (`unmatched_patterns/1`), not the scope's,
  # so a typo fails every run while a scope that plans nothing (an empty diff) still
  # passes. `--core` refuses such a pattern itself, as the usage error it always was
  # (`core_files/1`). Under `unmatched_core: :warn` the run goes on and its inventory warns
  # (HOL-176). So a widening of `--changed` to the core (HOL-212) meets a pattern that
  # names nothing only under `:warn`, where leaving the pattern out is what `:warn` means.
  defp check_core(%Config{unmatched_core: :warn}, _scope), do: :ok
  defp check_core(_config, %{core: true}), do: :ok

  defp check_core(config, _scope) do
    case unmatched_patterns(config) do
      [] -> :ok
      patterns -> {:error, unmatched_config_error(patterns)}
    end
  end

  defp unmatched_config_error(patterns) do
    names = Enum.map_join(patterns, ", ", &inspect/1)

    {subject, object} =
      case patterns do
        [_one] ->
          {"the core pattern #{names} names",
           "it, or set unmatched_core: :warn to hold the code it means"}

        _many ->
          {"the core patterns #{names} name",
           "them, or set unmatched_core: :warn to hold the code they mean"}
      end

    Loader.error(
      "#{subject} no source file under paths (less exclude): fix or remove #{object} to " <>
        "the changed threshold with a warning",
      %{patterns: Enum.map(patterns, &pattern_name/1)}
    )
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
  # defines. Every run but a `--core` one stops on them (`check_core/2`, HOL-186), and under
  # `unmatched_core: :warn` its inventory warns of them instead (HOL-176), as the code they
  # mean is held to the `changed` threshold; `--core` stops on them (`core_files/1`). It is
  # cheap enough for every run: a module pattern is looked for only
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
    do: {:ok, whole(sources(config)), scope, false}

  defp files(%{kind: :files} = scope, config, _git, _opts) do
    with {:ok, files, scope} <- named(scope, config), do: {:ok, files, scope, false}
  end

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
         {:ok, untracked} <- Git.untracked(git, config.root),
         {:ok, tested, followed} <-
           tested(changed, config, {git, base}, opts) do
      # `union/2` groups by path, so a file both changed and untracked is planned once.
      # juggernaut:ignore[operand_swap] order only: union/2 groups by path, resolve/3 sorts
      paths = Enum.filter(changed ++ untracked, &in_scope?(&1, config))
      files = union(whole(paths), tested)

      configs = config_files(config)
      # juggernaut:ignore[operand_swap] order only: widen/3 sorts the names
      widening = Enum.filter(changed ++ untracked, &widens?(&1, config, configs))
      {files, warnings} = widen(files, widening, config)

      # Only an untracked file the scope looks at is something found (review-0.6.0-e R2-N1).
      looked_at = Enum.filter(untracked, &(in_scope?(&1, config) or widens?(&1, config, configs)))
      # juggernaut:ignore[operand_swap] head_only?/4 asks only whether the two found anything
      base_is_head = head_only?(git, config.root, base, changed ++ looked_at)
      scope = followed_by_name(%{scope | ref: ref}, followed)
      {:ok, files, scope, base_is_head, warnings}
    end
  end

  # HOL-212: a change to a file every test can depend on, outside the source and test
  # files, can weaken any test (a fake many tests rely on, a configured value, a test
  # library bumped in mix.lock), yet no changed source or test file shows it. Such a change
  # adds the core, whole: the code a weakened test must not let through. A core pattern
  # that names nothing gets here only under `unmatched_core: :warn` (`check_core/2` runs
  # first): it is left out (every run warns of it), and with no core file there is nothing
  # to add, so the warning says to run `--full` instead. The warning keeps the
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

  # The code the changed (edited, deleted or added) test files cover
  # (`Juggernaut.Plan.Tested`), and those the index does not know, followed by name
  # (HOL-299), less those added since the base. `require_index` refuses those a whole run
  # probed no other content of (`:unknown`) that existed at the base: a test added since
  # had no coverage to lose, so it is followed by name and nothing is said of it, and
  # a rename's old path is followed when the index knows that. The coverage index, and
  # what was added or renamed since the base, are read only when a test file changed.
  defp tested(changed, config, compared, opts) do
    case Tested.test_files(changed, Config.test_paths(config)) do
      [] -> {:ok, [], []}
      tests -> follow(tests, changed, config, compared, opts)
    end
  end

  defp follow(tests, changed, config, {git, base} = compared, opts) do
    index = Keyword.get_lazy(opts, :index, fn -> read_index(config.root) end)

    with {:ok, %{added: added, renamed: renamed}} <- Git.changes(git, config.root, base),
         knowledge = Tested.knowledge(tests, index, renamed, facts(changed, config, compared)),
         lost = Enum.filter(tests, &(knowledge[&1].how == :unknown and &1 not in added)),
         :ok <- require_index(config, Enum.map(lost, &{&1, knowledge[&1]})) do
      # A new test cannot have weakened anything, so nothing is said of it. A rename's new
      # path is no new test.
      old = Enum.reject(tests, &(&1 in added and not is_map_key(renamed, &1)))
      test_paths = Config.test_paths(config)
      keep? = &in_scope?(&1, config)

      {:ok, Tested.files(tests, config, test_paths, knowledge, keep?),
       Tested.followed_by_name(old, config, test_paths, knowledge, keep?)}
    end
  end

  # The files that can change `Config.mutant_rules/1`: the config, and Juggernaut's version.
  @rules [".juggernaut.exs", "mix.exs", "mix.lock"]

  # What `Tested.knowledge/4` asks of the project. A source file that is gone from the tree
  # but was at the base went on this branch: what took its code is in the changed files.
  defp facts(changed, config, {git, base}) do
    at_base? = &(Git.at?(git, config.root, base, &1) == {:ok, true})

    %{
      now: &Index.file_hash(config.root, &1),
      base: &if(at_base?.(&1), do: base_hash(git, config.root, base, &1)),
      rules: Config.mutant_rules(config),
      rules_changed?: Enum.any?(changed, &(&1 in @rules)),
      gone?: &(not File.regular?(Path.join(config.root, &1)) and not at_base?.(&1))
    }
  end

  # The hash of `test`'s content at `base`, nil when git cannot read it: no content a whole
  # run probed is then taken for the base's, and the run says so.
  defp base_hash(git, root, base, test) do
    case Git.content(git, root, base, test) do
      {:ok, content} -> Index.content_hash(content)
      {:error, _unreadable} -> nil
    end
  end

  defp require_index(%Config{require_index: true}, [_ | _] = tests) do
    {:error,
     Error.usage(
       "require_index: the coverage index does not know the changed test files " <>
         Enum.map_join(tests, ", ", fn {test, known} -> test <> ran_gone(known.gone) end) <>
         new_rules(Enum.any?(tests, fn {_test, known} -> known[:new_rules] end)) <>
         ", which existed at the base, so they would be followed by name, not by what " <>
         "they ran; only a --full run learns all a test covers: on the base, run mix " <>
         "juggernaut --full --max-mutants 1 (it stops after one mutant, so it exits 1); in " <>
         "CI, run it at each release tag, save the index (_build/juggernaut/coverage) " <>
         "keyed by the tag, and have every other run restore the newest one and never save it",
       %{option: "require_index", tests: Enum.map(tests, &elem(&1, 0))}
     )}
  end

  defp require_index(_config, _tests), do: :ok

  # The source files a test ran when the index was built that are gone since (HOL-461).
  defp ran_gone([]), do: ""

  defp ran_gone(gone),
    do: " (when the index was built it ran #{Enum.join(gone, ", ")}, gone since)"

  # Whether a whole run probed a test, but under other rules (HOL-461).
  defp new_rules(true),
    do: " (the config or the Juggernaut version has changed since the index was built)"

  defp new_rules(_none), do: ""

  defp why_unknown(followed),
    do: ran_gone(Map.get(followed, :gone, [])) <> new_rules(followed[:new_rules])

  # The changed tests followed by name go in the scope, so the run warns of them and its
  # documents list them; a scope with none has no such key.
  defp followed_by_name(scope, []), do: scope
  # juggernaut:ignore[map_keyword] a resolved scope has no followed_by_name yet
  defp followed_by_name(scope, followed), do: Map.put(scope, :followed_by_name, followed)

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

      found = found(diff, Enum.map(new, & &1.path))
      # juggernaut:ignore[operand_swap] order only: the two share no path, resolve/3 sorts
      {:ok, new ++ changed, scope, head_only?(git, config.root, base, found)}
    end
  end

  # HOL-185: whether the diff compared HEAD with itself: it found nothing in the working
  # tree and its merge base is HEAD. A git that cannot name HEAD is not taken for HEAD.
  defp head_only?(git, root, base, []) do
    case git.(["rev-parse", "HEAD"], root) do
      {:ok, head} -> String.trim(head) == base
      {:error, _reason} -> false
    end
  end

  defp head_only?(_git, _root, _base, _found), do: false

  # What a since diff found in the working tree: its hunks, if any, and the untracked files
  # it keeps (review-0.6.0-e R2-N1).
  defp found("", untracked), do: untracked
  defp found(diff, untracked), do: [diff | untracked]

  defp since_files(%{files: []}, _config), do: {:ok, :paths}

  defp since_files(scope, config) do
    with {:ok, files, _scope} <- named(scope, config),
         do: {:ok, MapSet.new(files, & &1.path)}
  end

  defp diff_paths(:paths, config), do: config.paths
  defp diff_paths(only, _config), do: Enum.map(only, &(":(literal)" <> &1))

  defp kept?(:paths, path, config), do: in_scope?(path, config)
  defp kept?(only, path, _config), do: MapSet.member?(only, path)

  defp sources(config), do: Enum.reject(candidates(config), &excluded?(&1, config))

  # Every `.ex` file under `paths`, before `exclude`.
  defp candidates(config) do
    config.paths
    |> Enum.flat_map(&Path.wildcard(Path.join([config.root, &1, "**", "*.ex"])))
    |> Enum.map(&Path.relative_to(&1, config.root))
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
  The core files among `files` (a plan's) planned whole that are not in `scored`, the
  files with a scored core mutant, sorted (HOL-185). A file is core when a core glob
  matches it or it defines a module a module pattern names. Such a file holds no code
  Juggernaut mutates, or its every mutant was ignored, equivalent, not compiled or
  unproven, so a core score says nothing of its tests. A file planned in part is left
  out: the lines left out may hold its mutants.
  """
  @spec unscored_core(Config.t(), [file_plan()], MapSet.t(String.t())) :: [String.t()]
  def unscored_core(%Config{} = config, files, scored) do
    {globs, modules} = Enum.split_with(config.core, &file_pattern?/1)
    unscored = for %{path: path, lines: :all} <- files, not MapSet.member?(scored, path), do: path
    {by_glob, rest} = Enum.split_with(unscored, &glob_core?(globs, &1))

    # As in `unmatched_patterns/1`, a module pattern is looked for only in the files whose
    # text holds its last name, and those are parsed in parallel: in a `--full` run every
    # file outside the core is planned whole and scores no core mutant.
    names = Enum.map(modules, &last_name/1)
    mentioning = for path <- rest, mentions?(config.root, path, names), do: path

    by_module =
      for {path, found} <- Parallel.map(mentioning, &scan(config.root, &1)),
          Enum.any?(found, &module_core?(modules, &1.module)),
          do: path

    # juggernaut:ignore[operand_swap] order only: the two share no path, and are sorted
    Enum.sort(by_glob ++ by_module)
  end

  defp glob_core?(globs, path), do: Enum.any?(globs, &Glob.match?(&1, path))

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
  compile-time site count and ignore comments, and the ignore errors and warnings. A file that does not
  parse is a usage error. In a full scan, a raw or skip route that matched no call is a
  warning, and in any scan so are a core pattern that names nothing (HOL-176; a run gets
  here with one only under `unmatched_core: :warn`) and an exclude glob that excludes
  nothing (HOL-186).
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

  @doc """
  The mutants a run of the whole code base (outside the inner lane) plans in `files`, the
  ignored ones included: none in a file it leaves out (outside `paths`, or excluded), nor in
  one that does not parse.
  """
  @spec mutants_in(Config.t(), [String.t()]) :: [Juggernaut.Mutant.t()]
  def mutants_in(%Config{} = config, files) do
    for path <- sources(config),
        path in files,
        {:ok, %{mutants: mutants}} <- [mutate_file(%{path: path, lines: :all}, config, :gate)],
        mutant <- mutants,
        do: mutant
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
      files:
        Enum.map(
          results,
          &%{path: &1.file, compile_time: &1.compile_time, directives: &1.directives}
        ),
      errors: Enum.flat_map(results, & &1.errors),
      warnings:
        plan.warnings ++
          Enum.flat_map(results, & &1.warnings) ++
          unused ++
          unmatched_core_warning(config) ++
          followed_warnings(plan.scope) ++
          unused_exclude_warnings(config) ++ deprecated_prefix_warning(results, config)
    }
  end

  # HOL-217: the comments of a deprecated prefix (`mutare:ignore`) that ignored a planned
  # mutant only because the default ignore_prefixes lists it, in one warning per run: the
  # first five by file and line, and how many more.
  defp deprecated_prefix_warning(results, config) do
    honoured =
      for result <- results,
          %{ignore: %{prefix: prefix, line: line}} <- result.mutants,
          prefix in config.deprecated_prefixes,
          uniq: true,
          do: {result.file, line}

    case Enum.sort(honoured) do
      [] -> []
      honoured -> [deprecation(honoured)]
    end
  end

  defp deprecation(honoured) do
    {shown, rest} = Enum.split(honoured, 5)
    places = Enum.map_join(shown, ", ", fn {file, line} -> "#{file}:#{line}" end)
    more = if rest == [], do: "", else: " and #{length(rest)} more"

    {count, pronoun} =
      case honoured do
        [_one] -> {"1 mutare:ignore comment was", "it"}
        many -> {"#{length(many)} mutare:ignore comments were", "them"}
      end

    %{
      code: :deprecated_ignore_prefix,
      message:
        "#{count} honoured (#{places}#{more}) only because the default ignore_prefixes " <>
          "lists mutare:ignore, which 1.0 drops: write juggernaut:ignore with a reason " <>
          ~s(instead, or list "mutare:ignore" in ignore_prefixes to keep #{pronoun}),
      file: nil,
      line: nil
    }
  end

  # HOL-186: an exclude glob that excludes no `.ex` file under `paths` is only a warning,
  # as in Stryker: it cannot hold code to the wrong threshold, only fail to leave code out.
  defp unused_exclude_warnings(config) do
    candidates = candidates(config)

    for glob <- config.exclude, not Enum.any?(candidates, &Glob.match?(glob, &1)) do
      %{
        code: :unused_exclude,
        message: "the exclude glob #{inspect(glob)} excludes no source file under paths",
        file: ".juggernaut.exs",
        line: nil
      }
    end
  end

  # One warning per changed test the index does not know (HOL-299), or whose excluded tests
  # it does not (HOL-461).
  defp followed_warnings(scope) do
    for %{test: test, sources: sources} = followed <- Map.get(scope, :followed_by_name, []) do
      message =
        if followed[:excluded],
          do: excluded_message(test, sources),
          else: followed_message(test <> why_unknown(followed), sources)

      %{
        code: :test_followed_by_name,
        message: message,
        file: test,
        line: nil,
        sources: sources
      }
    end
  end

  # A test ExUnit excludes is never probed, so the index cannot say what only it covered.
  defp excluded_message(test, []),
    do:
      "some tests of the changed test #{test} were excluded when the coverage index was " <>
        "built, and no source file has its name, so code only they covered is not followed"

  defp excluded_message(test, sources),
    do:
      "some tests of the changed test #{test} were excluded when the coverage index was " <>
        "built, so it is followed by name too: #{Enum.join(sources, ", ")}, whole"

  # What a changed test file the coverage index does not know was followed by (HOL-299):
  # `sources`, its conventional source files, whole, beside anything the index has seen it
  # cover (HOL-461).
  defp followed_message(test, []),
    do:
      "the coverage index does not know the changed test #{test}, and no source file " <>
        "has its name, so code it covered at the base may not be followed"

  defp followed_message(test, sources),
    do:
      "the coverage index does not know the changed test #{test}, so it is followed by " <>
        "name: #{Enum.join(sources, ", ")}, whole"

  # Under the default `unmatched_core: :error` a run stopped on such patterns before its
  # inventory (`check_core/2`, or `core_files/1` under `--core`), so only `:warn` looks
  # for them again.
  defp unmatched_core_warning(%Config{unmatched_core: :warn} = config) do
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

  defp unmatched_core_warning(_config), do: []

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
