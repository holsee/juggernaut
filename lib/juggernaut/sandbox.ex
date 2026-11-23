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
  Dependencies are not copied: the compile reads them from the project's `deps/`
  through `MIX_DEPS_PATH`. Mutants never touch the working tree.
  """

  alias Juggernaut.Plan.Git
  alias Juggernaut.Sandbox.Sync
  alias Juggernaut.Store
  alias Juggernaut.Store.Layout

  @dirs ~w(lib test config priv)
  @files ~w(mix.exs mix.lock .formatter.exs)
  @skip ~w(_build deps .git node_modules .elixir_ls)

  @doc "The sandbox directory of the project at `root`."
  @spec dir(Path.t()) :: Path.t()
  def dir(root), do: root |> Store.root() |> Layout.sandbox_dir()

  @doc "The directories mirrored whole for a project whose configured source `paths` are given."
  @spec dirs([String.t()]) :: [String.t()]
  def dirs(paths \\ []), do: Enum.uniq(@dirs ++ paths)

  @doc "The root files always mirrored."
  @spec files() :: [String.t()]
  def files, do: @files

  @doc """
  Syncs the project at `root` into its sandbox. Options: `:sandbox` (default `dir/1`),
  `:paths` (configured source paths, mirrored too), `:overrides` (metamutant sources by
  relative path) and `:git` (a `Juggernaut.Plan.Git` runner, for tests).
  """
  @spec sync(Path.t(), keyword()) :: {:ok, Sync.report()} | {:error, Juggernaut.Error.t()}
  def sync(root, opts \\ []) do
    git = Keyword.get(opts, :git, &Git.run/2)

    Sync.run(root, Keyword.get(opts, :sandbox, dir(root)),
      dirs: dirs(Keyword.get(opts, :paths, [])),
      files: @files ++ project_files(git, root),
      overrides: Keyword.get(opts, :overrides, %{})
    )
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
