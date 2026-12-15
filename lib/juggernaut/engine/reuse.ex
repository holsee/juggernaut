defmodule Juggernaut.Engine.Reuse do
  @moduledoc """
  What a run takes from earlier work and leaves for later runs (design notes §7.3, §7.4):
  triage claims and the per-mutant result cache, as `Juggernaut.Engine` uses them.

    * `start/2`, when the run starts: the cache mode of the lane and request
      (`Juggernaut.Cache.mode/3`), the triage file, and whether this run may write the
      cache: the gate lane with the cache on, a commit, and a tree clean under `paths`,
      the test paths, `config/`, `priv/`, `mix.lock`, the path dependencies inside the
      repository and the data files of `cache_inputs` (the clean-HEAD rule). Only such a
      run measures footprints. The digest of the data files (`data_files/2`) joins the
      cache's globals; a run that may not write says why (`unwritable`). A `cache_inputs`
      glob that leaves the git repository is a config error when the run uses the cache,
      and a warning when it does not;
    * `triage/3`, before compile: the mutants whose claim applies become `equivalent`
      results and are not compiled; every claim on a mutant of the run is surfaced;
    * `lookup/5`, after the probe: the cache is loaded under the run's globals, the tests
      are checked for weakening since each entry's commit, and the jobs whose entry
      stands become reused results instead of jobs (`[:juggernaut, :cache, :lookup]`), and
      why the others missed is kept (`miss`);
    * `record/4`, once the run is recorded: the new results of the jobs that ran are
      written to the cache, only if the tree is still clean at the same commit, so the
      hashes recorded are those of the code that was tested. What it wrote, or why
      nothing, is reported (`t:written/0`), and the inputs of the globals are written
      beside the cache (`Juggernaut.Cache.Inputs`).

  The globals hold the code that ran as the workers started too
  (`Juggernaut.Peer.Footprint.take_boot/0`, from the setup steps until the test files are
  loaded): a GenServer's `init/1`, or a closure made then, runs in no job, yet every job
  sees what it did. A run records it beside the cache, hashed as a footprint is (the
  functions that ran, the code around them in their files, the files compiled into them,
  and every file with a function `@on_load` runs), and the next run's globals take it only
  while it stands: any edit to one of those files drops every cached result, unless the
  edit is inside a function of the file that did not run and the file does not count
  whole. A file that counts whole drops them on any edit to its code, a compile-time input
  or an `@on_load` file on any change, a comment included; a module the test helper
  compiles again (`Mimic.copy/1`) counts as run, every function of it. They hold what
  each test file runs as it loads, outside its tests, too
  (`Juggernaut.Cache.Footprint.loads/1`), as no worker starts when the cache answers every
  job. A run whose workers ran other code as they started writes its results under new
  globals, without those of the runs before, and says why for the next run
  (`Juggernaut.Cache.Inputs.restarted/2`).
  """

  alias Juggernaut.Cache
  alias Juggernaut.Cache.CompileInputs
  alias Juggernaut.Cache.Docs
  alias Juggernaut.Cache.Footprint
  alias Juggernaut.Cache.Inputs
  alias Juggernaut.Cache.Shard
  alias Juggernaut.Cache.Weakening
  alias Juggernaut.Config.Loader
  alias Juggernaut.Error
  alias Juggernaut.Sandbox
  alias Juggernaut.Store.Layout
  alias Juggernaut.Telemetry
  alias Juggernaut.Triage

  @type t :: %{
          optional(:lookup) => %{
            hits: non_neg_integer(),
            misses: non_neg_integer(),
            recorded_ms: non_neg_integer()
          },
          mode: Cache.mode(),
          writable?: boolean(),
          commit: String.t() | nil,
          triage: Triage.t(),
          claims: [map()],
          weakening: [map()],
          cache: Cache.t() | nil,
          tests: %{String.t() => String.t()},
          data: String.t() | nil,
          data_hashes: [{String.t(), String.t()}],
          env_hashes: [{String.t(), String.t()}],
          docs: [String.t()],
          build_key: String.t(),
          unwritable: String.t() | nil,
          inputs: Inputs.t() | nil,
          globals_of:
            {String.t() | nil, String.t(), [{String.t(), String.t()}], String.t()} | nil,
          miss: miss() | nil,
          unkeyed: [String.t()],
          warnings: [map()]
        }

  @typedoc """
  Why the cache did not answer (`summary.reused.miss`): `globals`, why nothing was cached
  under this run's globals (`Juggernaut.Cache.Inputs.changed/2`; nil when something
  was), `mutants`, the misses by `t:Juggernaut.Cache.miss/0`, and `unkeyed`, the path
  dependencies outside the git repository, which no key covers (named from the root).
  Nil when the run did not read the cache.
  """
  @type miss :: %{
          globals: String.t() | nil,
          mutants: %{Cache.miss() => pos_integer()},
          unkeyed: [String.t()]
        }

  @doc """
  The reuse state of a run of `request` (`:root`, `:config`, `:lane`, `:cache`, `:git`,
  `:path_deps`) with test paths `test_paths`, or the config error of a `cache_inputs`
  glob that leaves the git repository in a run that uses the cache, or of a malformed
  triage file. Its `warnings` (`t:Juggernaut.View.Stream.event/0`) name such a glob in a
  run that does not use the cache, and each path dependency outside the repository
  (`unkeyed`) in one that does.
  """
  @spec start(map(), [String.t()]) :: {:ok, t()} | {:error, Error.t()}
  def start(request, test_paths) do
    mode = Cache.mode(request.lane, request.config.cache, Map.get(request, :cache, true))

    with {:ok, glob_warnings} <- inside_repository(request, mode),
         {:ok, triage} <- Triage.read(request.root) do
      {commit, unwritable} = writable(mode, request, test_paths)

      # Read in every mode: they key the sandbox's build too (`build_key/3`).
      hashes = Cache.data_hashes(request.root, data_files(request, test_paths))
      docs = named_docs(request, test_paths)
      env = env_hashes(request)
      cached? = mode != :off

      unkeyed = if cached?, do: elem(path_deps(request), 1), else: []

      # juggernaut:ignore[operand_swap] order only: a key in another order forces one compile more
      built_from = hashes ++ Cache.data_hashes(request.root, docs)

      {:ok,
       %{
         mode: mode,
         writable?: commit != nil,
         commit: commit,
         unwritable: unwritable,
         triage: triage,
         claims: [],
         weakening: [],
         cache: nil,
         tests: %{},
         data: if(cached?, do: Cache.digest(hashes, env)),
         data_hashes: if(cached?, do: hashes, else: []),
         env_hashes: if(cached?, do: env, else: []),
         docs: docs,
         build_key: build_key(request.root, built_from, env, test_paths),
         inputs: nil,
         globals_of: nil,
         miss: nil,
         unkeyed: unkeyed,
         warnings: glob_warnings ++ Enum.map(unkeyed, &unkeyed_warning/1)
       }}
    end
  end

  # The `cache_env` variables with a hash of each value in the request's environment.
  defp env_hashes(request),
    do: Cache.env_hashes(Map.get_lazy(request, :env, &System.get_env/0), request.config.cache_env)

  # What the sandbox's build rests on besides the sources Mix tracks
  # (`Juggernaut.Sandbox.stale_build?/2`, review C-1 and C-6): the data files, the
  # documents a source names (`named_docs/2`) and the `cache_env` values, which code can
  # read while it compiles (`File.read!/1`, `System.get_env/1` in a module body) without
  # Mix recompiling it when they change; every file under `config/`, which
  # `Application.compile_env/2` reads; and the cache key's other global inputs (review
  # R2-1): `mix.lock`, every file under `priv/` and every file under the test paths but
  # the tests (`*_test.exs`), which only the workers load. The same in every mode, so runs
  # with and without the cache do not force each other's compiles.
  defp build_key(root, hashes, env, test_paths) do
    files =
      ["config", "priv" | test_paths]
      |> Enum.flat_map(&tree(root, &1))
      |> Enum.reject(&String.ends_with?(&1, "_test.exs"))

    # juggernaut:ignore[operand_swap] order only: a key in another order forces one compile more
    Cache.digest(hashes ++ Cache.data_hashes(root, ["mix.lock" | files]), env)
  end

  # Every regular file under `dir` (relative to `root`), sorted.
  defp tree(root, dir),
    do:
      root
      |> Path.join(dir)
      |> Path.join("**/*")
      |> Path.wildcard(match_dot: true)
      |> Enum.filter(&File.regular?/1)
      |> Enum.map(&Path.relative_to(&1, root))

  # The commit a run may write the cache at, or nil with the reason it may not.
  defp writable(:read_write, request, test_paths) do
    case clean(request, test_paths) do
      {:ok, commit} -> {commit, nil}
      {:dirty, reason} -> {nil, "the tree was not clean when the run started: " <> reason}
    end
  end

  defp writable(:read, _request, _test_paths), do: {nil, "the inner lane only reads the cache"}
  defp writable(:off, request, _test_paths), do: {nil, off_reason(request)}

  defp off_reason(%{lane: :release}), do: "the release lane neither reads nor writes the cache"
  defp off_reason(%{config: %{cache: false}}), do: "cache: false in .juggernaut.exs"
  defp off_reason(_no_cache), do: "--no-cache"

  @doc """
  The full commit when the project at `request.root` is clean under what cached results
  rest on, else `nil` (`clean/2` says why).
  """
  @spec clean_commit(map(), [String.t()]) :: String.t() | nil
  def clean_commit(request, test_paths) do
    case clean(request, test_paths) do
      {:ok, commit} -> commit
      {:dirty, _reason} -> nil
    end
  end

  @doc """
  `{:ok, full commit}` when the project at `request.root` is clean under what cached
  results rest on, else `{:dirty, reason}`. Clean means `git status` lists nothing there,
  in the path dependencies inside the repository (`request.path_deps`) nor among the
  data files of `cache_inputs` (with `:tracked`, no tracked file outside the
  documentation is modified, nor a document `data_files/2` takes; with `:all_tracked`,
  none at all) and the project's `mix.exs`
  is tracked: a project inside a directory its repository ignores (whose files git status
  never lists) is never clean. Without git, or before the first commit, it is not clean.
  """
  @spec clean(map(), [String.t()]) :: {:ok, String.t()} | {:dirty, String.t()}
  def clean(request, test_paths) do
    git = &request.git.(&1, request.root)
    deps = request |> path_deps() |> elem(0) |> Enum.flat_map(&dep_specs/1)

    # juggernaut:ignore[operand_swap] pathspec order changes neither what git status lists nor its order
    specs = inputs(request.config.paths, test_paths) ++ deps

    with :ok <- unchanged(git.(["status", "--porcelain", "--" | specs])),
         :ok <- unchanged(git.(data_status(request.config.cache_inputs))),
         :ok <- named_docs_unchanged(request, test_paths, git),
         :ok <- tracked(git.(["ls-files", "--", "mix.exs"])) do
      head(git.(["rev-parse", "HEAD"]))
    end
  end

  defp unchanged({:ok, ""}), do: :ok
  defp unchanged({:ok, out}), do: {:dirty, "uncommitted changes in " <> listed(status_paths(out))}
  defp unchanged({:error, reason}), do: {:dirty, "git status failed: " <> first_line(reason)}

  defp tracked({:ok, "mix.exs" <> _tracked}), do: :ok
  defp tracked(_untracked), do: {:dirty, "mix.exs is not tracked by git"}

  defp head({:ok, head}), do: {:ok, String.trim(head)}
  defp head({:error, _reason}), do: {:dirty, "there is no commit to record the results at"}

  # The paths of `git status --porcelain` lines (`XY path`, or `XY from -> to`).
  defp status_paths(out) do
    for line <- String.split(out, "\n", trim: true),
        do: line |> String.slice(3..-1//1) |> String.split(" -> ") |> List.last()
  end

  defp listed(paths) when length(paths) <= 3, do: Enum.join(paths, ", ")

  defp listed(paths),
    do: Enum.join(Enum.take(paths, 3), ", ") <> " and #{length(paths) - 3} more"

  defp first_line(reason), do: reason |> to_string() |> String.split("\n") |> hd()

  # The documentation (`:tracked` leaves it out, design notes §7.3): the Markdown files at
  # the root (git's glob `*` does not cross `/`, so `personas/a.md` stays in), `docs/` and
  # `.github/`.
  @docs [":(exclude,glob)*.md", ":(exclude)docs", ":(exclude).github"]

  defp data_status(:tracked),
    do: ["status", "--porcelain", "--untracked-files=no", "--", "." | @docs]

  defp data_status(:all_tracked),
    do: ["status", "--porcelain", "--untracked-files=no", "--", "."]

  defp data_status(globs),
    do: ["status", "--porcelain", "--" | Enum.map(globs, &(":(glob)" <> &1))]

  # Under `:tracked`, a changed doc that a file under `paths` or the test paths names
  # (`named_docs/2`) is a changed input. The sources are listed only when a doc changed.
  defp named_docs_unchanged(%{config: %{cache_inputs: :tracked}} = request, test_paths, git) do
    with {:ok, out} when out != "" <-
           git.([
             "status",
             "--porcelain",
             "--untracked-files=no",
             "--",
             ":(glob)*.md",
             "docs",
             ".github"
           ]),
         # juggernaut:ignore[operand_swap] pathspec order changes neither what git lists nor its order
         {:ok, sources} <-
           git.(["ls-files", "-z", "--" | trimmed(request.config.paths ++ test_paths)]) do
      changed = out |> status_paths() |> Enum.filter(&Docs.doc?/1)

      # juggernaut:ignore[atom, boolean] an empty name reads as the root, a directory, which names nothing
      named = Docs.named(request.root, changed, String.split(sources, <<0>>, trim: true))
      if named == [], do: :ok, else: {:dirty, "uncommitted changes in " <> listed(named)}
    else
      {:ok, ""} -> :ok
      {:error, reason} -> {:dirty, "git status failed: " <> first_line(reason)}
    end
  end

  defp named_docs_unchanged(_request, _test_paths, _git), do: :ok

  @doc """
  The files outside the code and the tests that cached results rest on, relative to
  `request.root` (a file outside it starts with `../`) and sorted: those of
  `cache_inputs`, and every file git tracks in each path dependency inside the repository
  but its documentation and its tests (`request.path_deps`; its code is in no footprint,
  design notes §7.3).

  With `:all_tracked`, every file git tracks except the compiled Elixir sources (`.ex`)
  under `paths` (their functions are hashed one by one), the files under `test_paths`
  (test files are hashed one by one, the rest is in the coverage index's globals) and the
  triage file (claims apply on their own); with `:tracked` (the default), the same less
  the documentation (the Markdown files at the root, `docs/**`, `.github/**`), but for the
  documents named as a string (`"STANDARDS.md"`, `Juggernaut.Cache.Docs`) by a file under
  `paths` or the test paths that is not a test file: the code (which may read one where
  no footprint sees it, as an application's `start/2` does, review R2-2), a test helper,
  a file under test support, a data file. A document a test file names is an input only
  of the results of that file's tests (`named_docs/2`, review C-4). None without git. With a list of globs, every
  regular file matching one.
  """
  @spec data_files(map(), [String.t()]) :: [String.t()]
  def data_files(request, test_paths) do
    # juggernaut:ignore[operand_swap] order only: the list is made unique and sorted
    (inputs_files(request.config.cache_inputs, request, test_paths) ++ dep_files(request))
    |> Enum.uniq()
    |> Enum.sort()
  end

  @doc """
  Under `:tracked`, the documents (`Juggernaut.Cache.Docs.doc?/1`) that a file git tracks
  under `paths` or the test paths names as a string, sorted: what a test or the code reads
  at run time or while it compiles (HOL-140). Each is an input of the cached results that
  rest on a file naming it (`Juggernaut.Cache.entries/2`, review C-4), and of the
  sandbox's build. None with another `cache_inputs`, or without git.
  """
  @spec named_docs(map(), [String.t()]) :: [String.t()]
  def named_docs(%{config: %{cache_inputs: :tracked}} = request, test_paths) do
    case request.git.(["ls-files", "-z"], request.root) do
      {:ok, out} ->
        # juggernaut:ignore[operand_swap] order only: under?/2 asks whether any directory holds the file
        dirs = trimmed(request.config.paths ++ test_paths)
        # juggernaut:ignore[atom, boolean] an empty name is under no directory, so it is dropped
        {docs, files} = out |> String.split(<<0>>, trim: true) |> Enum.split_with(&Docs.doc?/1)
        Docs.named(request.root, docs, Enum.filter(files, &under?(&1, dirs)))

      {:error, _reason} ->
        []
    end
  end

  def named_docs(_request, _test_paths), do: []

  @doc """
  What cached results rest on besides the code, the tests and the globals every entry
  shares (`Juggernaut.cache_inputs/1`): `files`, the data files (`data_files/2`) and the
  documents a source names (`named_docs/2`), sorted; `env`, the `cache_env` names,
  sorted; and `unkeyed`, the path dependencies outside the repository, which no key
  covers.
  """
  @spec cache_inputs(map(), [String.t()]) :: %{
          files: [String.t()],
          env: [String.t()],
          unkeyed: [String.t()]
        }
  def cache_inputs(request, test_paths) do
    # juggernaut:ignore[operand_swap] order only: the files are sorted
    files = data_files(request, test_paths) ++ named_docs(request, test_paths)

    %{
      files: files |> Enum.uniq() |> Enum.sort(),
      env: request.config.cache_env |> Enum.uniq() |> Enum.sort(),
      unkeyed: request |> path_deps() |> elem(1)
    }
  end

  defp inputs_files(tracked, request, test_paths) when tracked in [:tracked, :all_tracked] do
    case request.git.(["ls-files", "-z"], request.root) do
      {:ok, out} ->
        paths = trimmed(request.config.paths)
        tests = trimmed(test_paths)

        files = String.split(out, <<0>>, trim: true)
        {docs, files} = Enum.split_with(files, &(tracked == :tracked and Docs.doc?(&1)))

        # juggernaut:ignore[operand_swap] order only: under?/2 asks whether any directory holds the file
        dirs = paths ++ tests
        # What a file no cached result is scoped to names is an input of every result.
        unscoped = Enum.filter(files, &(under?(&1, dirs) and not scoped?(&1, tests)))

        files
        |> Enum.reject(
          &(&1 == Triage.file_name() or (under?(&1, paths) and source?(&1)) or
              under?(&1, tests))
        )
        |> Enum.concat(Docs.named(request.root, docs, unscoped))

      {:error, _reason} ->
        []
    end
  end

  defp inputs_files(globs, request, _test_paths) do
    root = Path.expand(request.root)

    globs
    |> Enum.flat_map(&Path.wildcard(expanded(&1, root), match_dot: true))
    |> Enum.filter(&File.regular?/1)
    |> Enum.map(&Path.relative_to(&1, root, force: true))
  end

  # A glob with its literal prefix (up to the last `/` before the first wildcard) expanded
  # from `root`, and its pattern kept as written: `Path.expand/2` would read `{..` as a
  # directory.
  defp expanded(glob, root) do
    {literal, pattern} = split(glob)
    Path.join(Path.expand(literal, root), pattern)
  end

  defp split(glob) do
    case :binary.match(glob, ["*", "?", "[", "{"]) do
      :nomatch ->
        {glob, ""}

      {at, _length} ->
        cut =
          case :binary.matches(binary_part(glob, 0, at), "/") do
            [] -> 0
            slashes -> slashes |> List.last() |> elem(0) |> Kernel.+(1)
          end

        {binary_part(glob, 0, cut), binary_part(glob, cut, byte_size(glob) - cut)}
    end
  end

  # A path dependency at `spec` (from the root), as pathspecs: every file in it, less its
  # documentation (the Markdown files at its root, `docs/`, `.github/`, as `:tracked`
  # leaves out the project's) and its tests. Mix compiles more than `lib/` (`src/*.erl`,
  # custom `elixirc_paths`) and a function can read any file of it, so nothing else is
  # left out.
  defp dep_specs(spec),
    do: [
      spec,
      ":(exclude,glob)#{spec}/*.md",
      ":(exclude)#{spec}/docs",
      ":(exclude)#{spec}/.github",
      ":(exclude)#{spec}/test"
    ]

  # The files git tracks in the path dependencies inside the repository (`dep_specs/1`).
  defp dep_files(request) do
    for spec <- elem(path_deps(request), 0),
        {:ok, out} <- [request.git.(["ls-files", "-z", "--" | dep_specs(spec)], request.root)],
        file <- String.split(out, <<0>>, trim: true),
        do: file
  end

  # The path dependencies as git places them, `{inside, outside}`: the pathspec from the
  # root of each one inside the project's repository, resolved by git (through symlinks,
  # spelled as git spells it, whatever case `mix.exs` used), and each other one named from
  # the root. Git can list and diff only the first.
  defp path_deps(request) do
    root = Path.expand(request.root)
    here = located(request, root)

    placed =
      for dir <- Map.get(request, :path_deps, []),
          dir = Path.expand(dir, root),
          do: {dir, placed(here, located(request, dir))}

    {for({_dir, spec} <- placed, spec, do: spec),
     for({dir, nil} <- placed, do: Path.relative_to(dir, root, force: true))}
  end

  # The pathspec of a dependency in the project's repository (at `prefix` there), or nil.
  defp placed({top, prefix}, {top, dep}), do: pathspec(prefix, dep)
  defp placed(_here, _elsewhere), do: nil

  # `{top, prefix}` of the repository `dir` is in, as git resolves it, or nil.
  defp located(request, dir) do
    with {:ok, out} <-
           request.git.(
             ["-C", dir, "rev-parse", "--show-toplevel", "--show-prefix"],
             request.root
           ),
         [top, prefix | _rest] <- String.split(out, "\n") do
      {top, prefix}
    else
      _not_in_git -> nil
    end
  end

  # The path from the root (at `prefix` in the repository) to `dep` (at its own prefix).
  defp pathspec(prefix, dep),
    do: Path.relative_to(Path.join("/", dep), Path.join("/", prefix), force: true)

  defp unkeyed_warning(dep),
    do: %{
      code: :path_dep_outside_repository,
      message:
        "the path dependency #{dep} is outside the git repository, so no cache key covers " <>
          "it: after changing it, run with --lane release, and delete _build/juggernaut/cache " <>
          "to drop the old results (--no-cache neither reads nor refreshes them)",
      file: nil,
      line: nil
    }

  # `{git?, top}`: whether the project is in a git repository, and the top of it (without
  # git, the project itself).
  defp top(request) do
    case request.git.(["rev-parse", "--show-cdup"], request.root) do
      {:ok, cdup} -> {true, Path.expand(String.trim(cdup), request.root)}
      {:error, _reason} -> {false, Path.expand(request.root)}
    end
  end

  defp within?(path, dir), do: under?(path, [dir])

  # `{:ok, warnings}`, or the config error of `cache_inputs` globs that leave the
  # repository (or use `..` after a wildcard, so where they lead cannot be told before
  # matching) in a run that can read or write the cache: git could not say whether those
  # files are committed. A run that does not use the cache reads no glob, and one without
  # git never writes it, so each is warned and goes on.
  defp inside_repository(%{config: %{cache_inputs: globs}} = request, mode) when is_list(globs) do
    {git?, top} = top(request)

    case leaving(globs, request, top) do
      [] ->
        {:ok, []}

      outside when mode == :off ->
        {:ok, [glob_warning(outside, "this run does not use the cache")]}

      outside when not git? ->
        {:ok, [glob_warning(outside, "without git this run writes no cache")]}

      outside ->
        {:error,
         Error.config(
           "#{Loader.file_name()}: " <>
             outside_message(outside) <>
             "; git cannot tell whether they are committed, so name files inside it",
           %{file: Loader.file_name(), cache_inputs: outside}
         )}
    end
  end

  defp inside_repository(_tracked, _mode), do: {:ok, []}

  defp glob_warning(outside, why),
    do: %{
      code: :cache_inputs_outside_repository,
      message: outside_message(outside) <> "; #{why}, so it goes on",
      file: Loader.file_name(),
      line: nil
    }

  defp leaving(globs, request, top) do
    root = Path.expand(request.root)

    Enum.reject(globs, fn glob ->
      {literal, pattern} = split(glob)
      not dotdot?(pattern) and within?(Path.expand(literal, root), top)
    end)
  end

  defp dotdot?(pattern), do: ".." in String.split(pattern, ["/", "{", "}", ","])

  defp outside_message(globs),
    do:
      "cache_inputs names files outside the git repository, or uses .. after a wildcard " <>
        "(#{Enum.map_join(globs, ", ", &inspect/1)})"

  defp trimmed(dirs), do: Enum.map(dirs, &String.trim_trailing(&1, "/"))

  # A compiled Elixir source, whose functions a footprint hashes: Mix compiles only `.ex`
  # files, so an `.exs` file under `paths` (read with `Code.eval_file`) is data.
  defp source?(file), do: Path.extname(file) == ".ex"

  defp under?(file, dirs),
    do: Enum.any?(dirs, &(file == &1 or String.starts_with?(file, &1 <> "/")))

  # A file some cached results are scoped to, so what it names is an input of those
  # results only (`named_docs/2`): a test file (`*_test.exs`) under the test paths, which
  # runs only in the jobs that ran its tests. Not a compiled source: code may run where no
  # footprint sees it, as an application's `start/2` does at boot (review R2-2).
  defp scoped?(file, tests), do: under?(file, tests) and String.ends_with?(file, "_test.exs")

  @doc "The pathspecs a run's results rest on: `paths`, the test paths, `config`, `priv`, `mix.lock`."
  @spec inputs([String.t()], [String.t()]) :: [String.t()]
  def inputs(paths, test_paths),
    do: Enum.uniq(paths ++ test_paths ++ ["config", "priv", "mix.lock"])

  @doc """
  The pathspecs whose uncommitted changes make a run dirty (`Juggernaut.Engine.Checkout`):
  `inputs/2`, `mix.exs`, the configuration `.juggernaut.exs` and the triage file, since
  the options and the claims decide what runs and how it is scored.
  """
  @spec checkout_inputs([String.t()], [String.t()]) :: [String.t()]
  def checkout_inputs(paths, test_paths),
    do: inputs(paths, test_paths) ++ ["mix.exs", ".juggernaut.exs", Triage.file_name()]

  @doc """
  Splits `mutants` by their triage claims: `{equivalent results, the mutants still to
  run}`, with the claims of the run kept in the state.
  """
  @spec triage(t(), [Juggernaut.Mutant.t()], Path.t()) ::
          {[Juggernaut.Result.t()], [Juggernaut.Mutant.t()], t()}
  def triage(%{triage: %Triage{entries: []}} = reuse, mutants, _root), do: {[], mutants, reuse}

  def triage(reuse, mutants, root) do
    {hashes, _cache} =
      Enum.map_reduce(mutants, %{}, fn mutant, cache ->
        {hash, cache} = Triage.function_hash(root, mutant, cache)
        {{mutant.id, hash}, cache}
      end)

    hashes = Map.new(hashes)
    outcome = Triage.classify(reuse.triage, mutants, &Map.fetch!(hashes, &1.id))
    equivalent = MapSet.new(outcome.results, & &1.mutant_id)
    live = Enum.reject(mutants, &MapSet.member?(equivalent, &1.id))
    {outcome.results, live, %{reuse | claims: outcome.claims}}
  end

  @doc """
  The jobs of `jobs` the cache answers: `{reused results, the jobs still to run, the
  state}`. `ctx` holds the run's `:root`, `:run_id`, `:store`, `:fingerprint`,
  `:test_paths`, `:git`, the index's `:current` hashes (`globals`, `tests`) and the boot
  `:inventory`. With the cache off, every job runs. The lookup's counts are told
  (`Juggernaut.Telemetry.cache_lookup/2`) unless `ctx` has `tell?: false`; they are kept
  in the state's `:lookup` either way, for a caller to tell once it knows the lookup is
  the run's (`told/2`).
  """
  @spec lookup(t(), [map()], map()) :: {[Juggernaut.Result.t()], [map()], t()}
  def lookup(%{mode: :off} = reuse, jobs, _ctx), do: {[], jobs, reuse}

  def lookup(reuse, jobs, ctx) do
    priv = Cache.priv(ctx.root)
    # Compiled by now: what each protocol dispatch reaches (review C-3).
    protocols = Cache.protocols(Sandbox.dir(ctx.root))
    loads = loads(ctx.root, Map.keys(ctx.current.tests))
    data = reuse.data |> with_protocols(protocols) |> with_loads(loads)
    path = Layout.cache_file(ctx.store)
    boot = standing_boot(Inputs.read(path), ctx.root)
    globals_of = {ctx.fingerprint, ctx.current.globals, priv, data}
    globals = globals(globals_of, boot)

    inputs =
      Inputs.new(
        globals,
        ctx.fingerprint,
        ctx.current.globals,
        priv,
        reuse.data_hashes,
        reuse.env_hashes,
        protocols,
        boot
      )
      |> Inputs.with_loads(loads)

    files = Enum.map(jobs, & &1.mutant.file)
    cache = Cache.load(path, globals, files)
    weakened = Weakening.check(ctx.root, Cache.commits(cache), ctx.test_paths, ctx.git)
    # juggernaut:ignore[operand_swap] order only: a set
    invalid = MapSet.new(weakened.failed ++ Enum.map(weakened.findings, & &1.commit))

    outcome =
      Cache.lookup(cache, jobs, %{
        root: ctx.root,
        tests: ctx.current.tests,
        inventory: ctx.inventory,
        invalid_commits: invalid
      })

    stats = Map.take(outcome.stats, [:hits, :misses, :recorded_ms])
    if Map.get(ctx, :tell?, true), do: Telemetry.cache_lookup(ctx.run_id, stats)

    reuse = %{
      reuse
      | cache: cache,
        tests: ctx.current.tests,
        weakening: Enum.map(weakened.findings, &finding/1),
        inputs: inputs,
        globals_of: globals_of,
        miss: %{
          globals: globals_miss(path, inputs, outcome.misses),
          mutants: outcome.stats.reasons,
          unkeyed: reuse.unkeyed
        }
    }

    {Enum.map(outcome.reused, &elem(&1, 1)), outcome.misses, Map.put(reuse, :lookup, stats)}
  end

  @doc """
  Tells the counts of the lookup that gave `reuse` (`lookup/3` with `tell?: false`), as
  the run's; nothing when the cache was off.
  """
  @spec told(t(), String.t()) :: :ok
  def told(%{lookup: stats}, run_id), do: Telemetry.cache_lookup(run_id, stats)
  def told(_reuse, _run_id), do: :ok

  # The globals of `globals_of` (the config fingerprint, the index's globals, priv/ and the
  # data digest) and the code that ran as the workers started (`boot`, a recorded
  # footprint, of which `standing_boot/2` kept only the files that stand): their keys and
  # hashes, so a file of it that no longer stands (any edit but inside a function that did
  # not run) changes them. With none recorded they are the globals of the other parts alone.
  defp globals({fingerprint, index, priv, data}, boot) when boot == %{},
    do: Cache.globals_of(fingerprint, index, priv, data)

  defp globals({fingerprint, index, priv, data}, boot) do
    started = Map.new(boot, fn {file, recorded} -> {file, recorded["functions"]} end)
    started = started |> :erlang.term_to_binary([:deterministic]) |> Footprint.sha()
    # juggernaut:ignore[string, tuple] the label only: the digest still changes with the code
    data = Cache.digest([{"data", data}, {"boot", started}])
    Cache.globals_of(fingerprint, index, priv, data)
  end

  # Of the code recorded as run when the workers last started (`previous.boot`), the files
  # that still stand: all of them, unless an edit to that code drops the cache.
  defp standing_boot(nil, _root), do: %{}

  defp standing_boot(%{boot: boot}, root) do
    current = Footprint.current(root, [boot])
    Map.filter(boot, fn {file, recorded} -> Footprint.stands?(%{file => recorded}, current) end)
  end

  # The data digest with the protocols the sandbox was compiled with: a protocol
  # implementation added in a new file is in no footprint and no compile graph, since it is
  # linked at consolidation, so a change to them drops the whole cache.
  defp with_protocols(data, []), do: data
  # juggernaut:ignore[string, tuple] the label only: the digest still changes with the protocols
  defp with_protocols(data, protocols), do: Cache.digest([{"data", data} | protocols])

  # The code each test file runs as it loads, outside its tests (`Footprint.loads/1`), for
  # the files that run any: it runs before any job, and when the cache answers every job no
  # worker starts to count it, so a change to it drops the whole cache. So does a change to
  # a file its load code names (`Footprint.load_names/1`), from the root or from the test
  # file's directory: what it reads there also runs before any job (round 7d, rule E). Each
  # such file is an entry of its own, so a miss names it (round 7e).
  # A module its load code calls is known outside it when the sandbox built it (the
  # project's code, test support and dependencies) or the VM can load it (round 7d).
  # A test switches the rules off (`:cache_load_rules?` false, HOL-610's closure): the cache
  # then reuses past what they see, and only the verification of cached kills keeps a gate
  # true (`Juggernaut.Engine.Verify`).
  defp loads(root, test_files) do
    if Application.get_env(:juggernaut, :cache_load_rules?, true),
      do: load_digests(root, test_files),
      else: []
  end

  defp load_digests(root, test_files) do
    known = Cache.known(Sandbox.dir(root))

    loads =
      for file <- Enum.sort(test_files),
          {:ok, source} <- [File.read(Path.join(root, file))],
          digest <- [Footprint.loads(source, known)],
          digest != nil,
          entry <- [
            {file, digest} | named_hashes(root, file, Footprint.load_names(source, known))
          ],
          do: entry

    loads |> Enum.uniq() |> Enum.sort()
  end

  # The content of each named file, or the names in a named directory inside the project
  # but its root, by its path: a directory outside, or the root, holds files no test reads
  # whose names change as work goes on (round 7e).
  defp named_hashes(root, file, names) do
    for name <- names,
        not String.contains?(name, [<<0>>, "\n"]),
        path <- Enum.uniq([name, Path.join(Path.dirname(file), name)]),
        hash <- named_hash(root, path),
        do: {path, hash}
  end

  # A path the user cannot read (a root-owned directory of mode 700) is an entry of its own
  # rather than a crash: a change in whether it can be read is then a miss that names it.
  defp named_hash(root, path) do
    full = Path.expand(path, root)

    cond do
      File.regular?(full) ->
        [readable(File.read(full))]

      File.dir?(full) and String.starts_with?(full, Path.expand(root) <> "/") ->
        [readable(listing(full))]

      true ->
        []
    end
  end

  defp listing(dir),
    do: with({:ok, names} <- File.ls(dir), do: {:ok, names |> Enum.sort() |> Enum.join(<<0>>)})

  defp readable({:ok, content}), do: Footprint.sha(content)
  # juggernaut:ignore[string] the label only: the entry still changes with readability
  defp readable({:error, reason}), do: Footprint.sha("unreadable: #{inspect(reason)}")

  defp with_loads(data, []), do: data

  # juggernaut:ignore[string, tuple] the label only: the digest still changes with the code
  defp with_loads(data, loads),
    do:
      Cache.digest([
        {"data", data} | Enum.map(loads, fn {file, sha} -> {"loads:" <> file, sha} end)
      ])

  # Why nothing was cached under these globals, or nil when something was: then, when a job
  # missed and the last write started the cache over (`started/3`), why it did.
  defp globals_miss(path, inputs, misses) do
    previous = Inputs.read(path)

    cond do
      not File.dir?(Shard.dir(path, inputs.globals)) ->
        Inputs.changed(previous, inputs, Shard.cached?(path))

      misses != [] and previous != nil and previous.globals == inputs.globals and
          is_binary(previous.restarted) ->
        "the last run that wrote the cache started it over, without the results before it: " <>
          previous.restarted

      true ->
        nil
    end
  end

  defp finding(finding) do
    %{
      "kind" => Atom.to_string(finding.kind),
      "file" => finding.file,
      "detail" => finding.detail,
      "commit" => finding.commit
    }
  end

  @doc """
  Whether this run may write the cache when it ends: the lane writes, the tree was clean
  when it started and the cache was loaded. `recordable?/2` adds that the tree is still
  clean.
  """
  @spec writable?(t()) :: boolean()
  def writable?(%{writable?: true, cache: %Cache{}}), do: true
  def writable?(_reuse), do: false

  @typedoc """
  What a run wrote to the cache (`summary.cache_written`): whether it wrote, how many
  entries, and why it wrote none.
  """
  @type written :: %{written: boolean(), entries: non_neg_integer(), reason: String.t() | nil}

  @doc """
  Whether this run writes the cache when it ends: it may write (`writable?`) and the tree
  is still clean at the commit it started on. `ctx` is as for `record/4`.
  """
  @spec recordable?(t(), map()) :: boolean()
  def recordable?(reuse, ctx), do: recording(reuse, ctx) == :ok

  defp recording(%{writable?: true, cache: %Cache{}} = reuse, ctx) do
    case clean(ctx, ctx.test_paths) do
      {:ok, commit} when commit == reuse.commit -> :ok
      {:ok, _moved} -> {:skip, "HEAD moved during the run"}
      {:dirty, reason} -> {:skip, "the tree changed during the run: " <> reason}
    end
  end

  defp recording(reuse, _ctx), do: {:skip, skipped(reuse).reason}

  @doc """
  What a run that does not reach the cache's writing wrote: nothing, with the reason
  (the cache is off or only read, the tree was not clean when the run started, or no
  job looked the cache up).
  """
  @spec skipped(t()) :: written()
  def skipped(reuse),
    do: not_written(reuse.unwritable || "no mutant job ran, so there was nothing to record")

  defp not_written(reason), do: %{written: false, entries: 0, reason: reason}

  @doc """
  Writes the cache entries of the `jobs` that ran in `run` (their results, with the
  footprints by mutant id), when `recordable?/2` holds, and says what it wrote. `ctx`
  is as for `lookup/3` plus `:config`, `:footprints` and `:compile_inputs` (a function
  giving the compile-time inputs, `Juggernaut.Cache.CompileInputs`, called only when there
  is a result to record).
  """
  @spec record(t(), Juggernaut.Run.t(), [map()], map()) :: {:ok, written()} | {:error, Error.t()}
  def record(reuse, run, jobs, ctx) do
    case recording(reuse, ctx) do
      :ok -> write(reuse, run, jobs, ctx)
      {:skip, reason} -> {:ok, not_written(reason)}
    end
  end

  @doc """
  Writes the cache entries as `record/4` does, once the caller has checked
  `recordable?/2`, and the inputs they were written under (`Juggernaut.Cache.Inputs`).
  """
  @spec write(t(), Juggernaut.Run.t(), [map()], map()) :: {:ok, written()} | {:error, Error.t()}
  def write(%{cache: %Cache{} = cache} = reuse, run, jobs, ctx) do
    # A binding in `for` filters too: a job the run has no result for is left out.
    items =
      for %{mutant: mutant} <- jobs,
          result = run.results[mutant.id],
          do: {mutant, result, Map.get(ctx.footprints, mutant.id)}

    path = Layout.cache_file(ctx.store)

    with true <- items != [] || {:ok, not_written("no new result to record")},
         {:ok, %CompileInputs{} = compile} <- compile_inputs(ctx),
         record_ctx = %{
           root: ctx.root,
           tests: reuse.tests,
           run_id: run.id,
           commit: reuse.commit,
           paths: ctx.config.paths,
           controlled?: run.lane != :inner,
           compile: compile,
           docs: reuse.docs
         },
         entries = Cache.entries(items, record_ctx),
         true <- entries != %{} || {:ok, not_written("no new result to record")},
         {:boot, boot} <- boot(ctx, compile),
         {cache, inputs} = started(reuse, cache, boot, path),
         # Only the shards of the files that gained an entry are written again.
         # juggernaut:ignore[call_removal] a shard named twice is written twice, the same
         files = entries |> Map.values() |> Enum.map(& &1["file"]) |> Enum.uniq(),
         :ok <- Cache.write(path, Cache.put(cache, entries), files),
         :ok <- write_inputs(path, inputs) do
      {:ok, %{written: true, entries: map_size(entries), reason: nil}}
    end
  end

  # The footprint of the code the workers ran as they started, as the files are now
  # (`Juggernaut.Engine` gives the functions, `:incomplete` when one worker could not count
  # them): without it an entry would miss an edit to that code, so nothing is written. Like
  # an entry, it rests on the compile-time inputs of its files too (`@limit
  # Limits.initial()` in a module that ran), and on every file under `paths` with a function
  # `@on_load` runs: it runs as its module loads, before that module is counted (what it
  # calls is counted).
  defp boot(ctx, compile) do
    with refs when is_list(refs) <- Map.get(ctx, :boot, []),
         refs = Enum.filter(refs, &Cache.under?(&1, ctx.config.paths)),
         files = refs |> Enum.map(&elem(&1, 0)) |> Enum.uniq(),
         {whole, exports} = CompileInputs.of(compile, files),
         whole = Enum.uniq(whole ++ on_load_files(ctx.root, ctx.config.paths)),
         exports = exports -- whole,
         scans = Footprint.scan(ctx.root, files ++ whole ++ exports),
         boot = Footprint.recorded(scans, refs, whole, exports),
         true <- Footprint.complete?(boot, refs) do
      {:boot, boot}
    else
      _incomplete ->
        {:ok, not_written("the code that ran as the workers started could not be measured")}
    end
  end

  defp on_load_files(root, paths) do
    for dir <- paths,
        path <- Path.wildcard(Path.join([root, dir, "**", "*.ex"])),
        {:ok, source} <- [File.read(path)],
        Footprint.on_load?(source),
        do: Path.relative_to(path, root)
  end

  # The cache and its inputs under the code that ran as the workers started this time.
  # When that is not what the cache was looked up under, nothing looked up rests on it:
  # the run's results go under new globals, alone.
  # When results were cached under the globals looked up, the inputs say why they are left
  # behind, for the next run that misses (`globals_miss/3`).
  defp started(reuse, cache, boot, path) do
    globals = globals(reuse.globals_of, boot)
    inputs = reuse.inputs && %{reuse.inputs | globals: globals, boot: boot}

    cond do
      globals == cache.globals ->
        {cache, inputs}

      inputs != nil and File.dir?(Shard.dir(path, cache.globals)) ->
        {%Cache{globals: globals}, Inputs.restarted(inputs, reuse.inputs)}

      true ->
        {%Cache{globals: globals}, inputs}
    end
  end

  # The compile-time inputs entries rest on (HOL-183), read once there is a result to
  # record. Without them an entry would miss a change to one, so nothing is written.
  defp compile_inputs(ctx) do
    case ctx.compile_inputs.() do
      {:ok, %CompileInputs{} = compile} ->
        {:ok, compile}

      {:error, reason} ->
        {:ok, not_written("the compile-time inputs could not be read: " <> reason)}
    end
  end

  defp write_inputs(_path, nil), do: :ok

  defp write_inputs(path, inputs) do
    case Inputs.write(path, inputs) do
      :ok ->
        :ok

      {:error, reason} ->
        {:error,
         Error.infrastructure("cannot write #{Inputs.file(path)}: #{inspect(reason)}", %{
           category: "filesystem",
           retry: false
         })}
    end
  end
end
