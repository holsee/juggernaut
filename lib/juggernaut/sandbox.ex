defmodule Juggernaut.Sandbox do
  @moduledoc """
  The persistent mirror of the project that mutants are compiled and run in
  (`DESIGN.md` §10.2): `_build/juggernaut/sandbox/`, a Mix project of its own with its
  own `_build/test`, at a stable path so Mix stays incremental.

  It mirrors what the project holds (`Juggernaut.Sandbox.Sync`): every file git lists
  for it (tracked, and untracked but not ignored), so files the application reads at
  run time come along (notbot's `personas/`), plus everything under `lib`, `test`,
  `config`, `priv` and the configured `paths`, ignored files included, and `mix.exs`,
  `mix.lock` and `.formatter.exs`. Without git only the latter are mirrored.
  Dependencies are mirrored too, into `deps_dir/1` next to the sandbox (`sync_deps/2`),
  and the compile reads them from there through `MIX_DEPS_PATH`: compiling a dependency
  can write into its own directory (phoenix copies templates into `priv/`), so the
  project's `deps/` is only ever read and may be read-only or shared. Mutants never
  touch the working tree.
  """

  alias Juggernaut.Engine.Checkout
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

    Sync.run(deps, deps_dir(sandbox), dirs: Enum.sort(names), skip: ["_build"], prune: false)
  end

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

    Sync.run(root, Keyword.get(opts, :sandbox, dir(root)),
      dirs: dirs(opts[:paths]),
      files: @files ++ project_files(git, root),
      overrides: opts[:overrides]
    )
  end

  # Outside a repository git has nothing to list: say so without letting it print
  # "fatal: not a git repository" on stderr. Inside one, a failure keeps its message.
  defp listing(args, root) do
    with {:ok, _git_dir} <- Checkout.quiet(["rev-parse", "--git-dir"], root),
         do: Git.run(args, root)
  end

  # The files git lists for the project; none when git cannot answer.
  defp project_files(git, root) do
    case git.(["ls-files", "-z", "--cached", "--others", "--exclude-standard"], root) do
      {:ok, out} -> out |> String.split(<<0>>, trim: true) |> Enum.reject(&skipped?/1)
      {:error, _reason} -> []
    end
  end

  defp skipped?(rel), do: rel |> Path.split() |> Enum.any?(&(&1 in @skip))
end
