defmodule Juggernaut.Sandbox do
  @moduledoc """
  The persistent mirror of the project that mutants are compiled and run in
  (design notes §10.2): `_build/juggernaut/sandbox/`, a Mix project of its own with its
  own `_build/test`, at a stable path so Mix stays incremental.

  It mirrors what the project holds (`Juggernaut.Sandbox.Sync`): every file git lists
  for it (tracked, and untracked but not ignored), so files the application reads at
  run time come along (a top-level data directory, say), plus everything under `lib`, `test`,
  `config`, `priv` and the configured `paths`, ignored files included, and `mix.exs`,
  `mix.lock` and `.formatter.exs`. Outside a repository only the latter are mirrored; in
  a repository root that git cannot read (a worktree whose gitdir is not mounted) the sync is
  an infrastructure error naming git, never a partial mirror.
  Dependencies are mirrored too, into `deps_dir/1` next to the sandbox (`sync_deps/2`),
  and the compile reads them from there through `MIX_DEPS_PATH`: compiling a dependency
  can write into its own directory (phoenix copies templates into `priv/`), so the
  project's `deps/` is only ever read and may be read-only or shared. Mutants never
  touch the working tree.
  """

  alias Juggernaut.Engine.Checkout
  alias Juggernaut.FileGuard
  alias Juggernaut.Plan.Git
  alias Juggernaut.Sandbox.Sync
  alias Juggernaut.Store
  alias Juggernaut.Store.Layout

  @dirs ~w(lib test config priv)
  @files ~w(mix.exs mix.lock .formatter.exs)
  @skip ~w(_build deps .git node_modules .elixir_ls)

  @sync_opts NimbleOptions.new!(
               sandbox: [type: :string],
               paths: [type: {:list, :string}, default: []],
               overrides: [type: {:map, :string, :string}, default: %{}],
               git: [type: {:fun, 2}]
             )

  @doc "The sandbox directory of the project at `root`."
  @spec dir(Path.t()) :: Path.t()
  def dir(root), do: root |> Store.root() |> Layout.sandbox_dir()

  @doc "The dependency mirror of `sandbox`: `<sandbox>_deps`."
  @spec deps_dir(Path.t()) :: Path.t()
  def deps_dir(sandbox), do: Path.expand(sandbox) <> "_deps"

  @doc """
  Mirrors the project's dependencies (`deps`, a `deps/` directory) into `deps_dir(sandbox)`,
  incrementally, as `Juggernaut.Sandbox.Sync` does. Everything a dependency holds is
  mirrored (`.git`, `.hex`, `priv`) except `_build` directories, and files a dependency
  writes into its own directory while it compiles are left in place.
  """
  @spec sync_deps(Path.t(), Path.t()) :: {:ok, Sync.report()} | {:error, Juggernaut.Error.t()}
  def sync_deps(deps, sandbox) do
    names =
      case File.ls(deps) do
        {:ok, names} -> Enum.filter(names, &File.dir?(Path.join(deps, &1)))
        {:error, _reason} -> []
      end

    Sync.run(deps, deps_dir(sandbox), dirs: names, skip: ["_build"], prune: false)
  end

  # The format of the sandbox's build. 2: compiled with the project config loaded (0.2.1);
  # a build of format 1 compiled the defaults of any config read at compile time.
  @build_format "2"

  @doc """
  Makes the sandbox's `_build` one of the current format: a build without
  `_build/juggernaut.build` naming it was made by an older Juggernaut, so `_build` is
  removed and the next compile builds the dependencies and the project again. Mix would
  not do it alone: a module that reads the config while it compiles is not recompiled
  when only the config it was compiled without changes.
  """
  @spec ensure_build_format(Path.t()) :: :ok | :rebuilt
  def ensure_build_format(sandbox) do
    build = Path.join(sandbox, "_build")
    stamp = Path.join(build, "juggernaut.build")

    if File.read(stamp) == {:ok, @build_format} do
      :ok
    else
      guard = [root: Path.expand(sandbox), caller: "the sandbox build"]
      {:ok, _removed} = FileGuard.rm_rf(Path.expand(build), guard)
      :ok = Store.write_atomic(Path.expand(stamp), @build_format, guard)
      :rebuilt
    end
  end

  @doc """
  Whether the project must be compiled again whole in `sandbox` (`mix compile --force`)
  before it runs under `key`: `key` (a digest of what code may read while it compiles that
  Mix does not track, such as the `cache_env` values and the data files of the cache key)
  differs from the one its last successful build was made under (`put_build_key/2`), or
  none is kept. Mix recompiles a module when a source or an `@external_resource` changes,
  not when `System.get_env/1` or a `File.read!/1` in its body would now give another
  value, so a mutant would run, and its result be cached, against the old compiled code
  (review C-1). A nil `key` (a run that does not use the cache) forces nothing.
  """
  @spec stale_build?(Path.t(), String.t() | nil) :: boolean()
  def stale_build?(_sandbox, nil), do: false
  def stale_build?(sandbox, key), do: File.read(key_file(sandbox)) != {:ok, key}

  @doc "Keeps `key` as the one `sandbox` was last built under (`stale_build?/2`); nil keeps none."
  @spec put_build_key(Path.t(), String.t() | nil) :: :ok
  def put_build_key(_sandbox, nil), do: :ok

  def put_build_key(sandbox, key) do
    # juggernaut:ignore[string] the guard's label, named only for a write that leaves its root
    guard = [root: Path.expand(sandbox), caller: "the sandbox build"]
    :ok = Store.write_atomic(Path.expand(key_file(sandbox)), key, guard)
  end

  @doc "The key `sandbox` was last built under (`put_build_key/2`), or nil."
  @spec build_key(Path.t()) :: String.t() | nil
  def build_key(sandbox) do
    case File.read(key_file(sandbox)) do
      {:ok, key} -> key
      {:error, _reason} -> nil
    end
  end

  defp key_file(sandbox), do: Path.join([sandbox, "_build", "juggernaut.key"])

  @doc """
  Whether the sandbox file `rel` is one a worker boots from: `mix.exs`, `mix.lock`, a file
  under `config/` or a source path, or a test path's `test_helper.exs` or `support/`
  (`Juggernaut.Sandbox.Watch` checks their content before every boot and after every job).
  """
  @spec boot_file?(String.t(), [String.t()], [String.t()]) :: boolean()
  def boot_file?(rel, paths, test_paths) do
    rel in ["mix.exs", "mix.lock"] or
      Enum.any?(["config" | paths], &under?(rel, &1)) or
      Enum.any?(test_paths, &test_boot_file?(rel, &1))
  end

  defp test_boot_file?(rel, dir),
    do: rel == Path.join(dir, "test_helper.exs") or under?(rel, Path.join(dir, "support"))

  defp under?(rel, dir), do: String.starts_with?(rel, String.trim_trailing(dir, "/") <> "/")

  @doc "The directories mirrored whole for a project whose configured source `paths` are given."
  @spec dirs([String.t()]) :: [String.t()]
  def dirs(paths \\ []), do: Enum.uniq(@dirs ++ paths)

  @doc "The root files always mirrored."
  @spec files() :: [String.t()]
  def files, do: @files

  @doc """
  Syncs the project at `root` into its sandbox. Options: `:sandbox` (default `dir/1`),
  `:paths` (configured source paths, mirrored too), `:overrides` (metamutant sources by
  relative path) and `:git` (a `Juggernaut.Plan.Git` runner, for tests). Unknown options
  raise.
  """
  @spec sync(Path.t(), keyword()) :: {:ok, Sync.report()} | {:error, Juggernaut.Error.t()}
  def sync(root, opts \\ []) do
    opts = NimbleOptions.validate!(opts, @sync_opts)
    git = Keyword.get(opts, :git, &listing/2)

    with {:ok, listed} <- project_files(git, root) do
      Sync.run(root, Keyword.get(opts, :sandbox, dir(root)),
        dirs: dirs(opts[:paths]),
        # juggernaut:ignore[operand_swap] Sync.run/3 takes its inputs as a set
        files: @files ++ listed,
        overrides: opts[:overrides]
      )
    end
  end

  # Outside a repository git has nothing to list: say so without letting it print
  # "fatal: not a git repository" on stderr. Inside one, a failure keeps its message.
  defp listing(args, root) do
    with {:ok, _git_dir} <- Checkout.quiet(["rev-parse", "--git-dir"], root),
         do: Git.run(args, root)
  end

  # The files git lists for the project: none when it is in no repository git can find,
  # an error when it is the root of one git cannot read (its own `.git`, such as a
  # worktree whose gitdir is not mounted): a mirror without them would lack files the app
  # reads at run time, and the boot would fail far from the cause. A `.git` only above
  # the root is left to git, which may rightly stop before it (a mount boundary).
  defp project_files(git, root) do
    case git.(["ls-files", "-z", "--cached", "--others", "--exclude-standard"], root) do
      # The empty name after the last NUL is no regular file, so Sync.run/3 drops it.
      {:ok, out} ->
        {:ok, out |> String.split(<<0>>) |> Enum.reject(&skipped?/1)}

      {:error, reason} ->
        if File.exists?(Path.join(root, ".git")),
          do: {:error, git_error(root, reason)},
          else: {:ok, []}
    end
  end

  defp git_error(root, reason) do
    Juggernaut.Error.infrastructure(
      "git cannot list the files of #{root}, which has a .git (#{reason}); " <>
        "the sandbox would miss files the app reads at run time. Make git work there " <>
        "(for a worktree, its gitdir must be reachable)",
      %{
        category: "sandbox",
        retry: false,
        phase: "compile",
        root: root
      }
    )
  end

  defp skipped?(rel), do: rel |> Path.split() |> Enum.any?(&(&1 in @skip))
end
