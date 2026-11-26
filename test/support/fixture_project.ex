defmodule Juggernaut.FixtureProject do
  @moduledoc """
  Copies of the fixture projects under `test/fixtures/` for end-to-end tests: the copy
  lives under the build path (so each checkout's copies are its own), depends on this
  checkout of Juggernaut by absolute path and uses its `mix.lock`; with `git: true` it is
  a git repository with one commit on `main`.

  A fresh copy keeps the sandbox mirror of the last one at the same path
  (`_build/juggernaut/sandbox`, its dependency mirror and its manifest), and nothing else:
  the sandbox is incremental by design (`Juggernaut.Sandbox`), so a run on the copy
  compiles only what changed since, instead of every dependency again. Runs, history,
  caches and the lock start empty. Paths are per test partition (`path/1`).
  """

  alias Juggernaut.Sandbox
  alias Juggernaut.Store
  alias Juggernaut.Store.Layout
  alias Juggernaut.TestPaths

  @repo Path.expand("../..", __DIR__)
  @entries ~w(lib test config priv mix.exs .juggernaut.exs .formatter.exs)

  @doc """
  `<build>/<name>` for this test partition: fixture copies, sandboxes and dependency
  directories that two partitions running at once would otherwise share.
  """
  @spec path(String.t()) :: Path.t()
  def path(name), do: Path.join(Mix.Project.build_path(), name <> TestPaths.tmp_dir_tag())

  @doc "Copies `fixture` to a fresh `fixture_<name>` (`path/1`) and returns its root."
  @spec copy!(String.t(), String.t(), keyword()) :: Path.t()
  def copy!(fixture, name, opts \\ []) do
    Juggernaut.TestCategory.integration!("Juggernaut.FixtureProject.copy!/3")
    source = Path.join([@repo, "test", "fixtures", fixture])
    root = path("fixture_" <> name)
    clear!(root)

    for entry <- @entries,
        File.exists?(Path.join(source, entry)),
        do: File.cp_r!(Path.join(source, entry), Path.join(root, entry))

    mix = root |> Path.join("mix.exs") |> File.read!()
    File.write!(Path.join(root, "mix.exs"), String.replace(mix, ~s("../../.."), inspect(@repo)))

    lock = Path.join(source, "mix.lock")
    lock = if File.exists?(lock), do: lock, else: Path.join(@repo, "mix.lock")
    File.cp!(lock, Path.join(root, "mix.lock"))

    if Keyword.get(opts, :git, false), do: commit!(root)
    root
  end

  @doc """
  Empties `root` but for its sandbox mirror (`Juggernaut.Sandbox.dir/1`, its dependency
  mirror and manifest) and the store's `LAYOUT` (without it, the store would be moved
  aside as one of an unknown layout), creating `root` if missing.
  """
  @spec clear!(Path.t()) :: :ok
  def clear!(root) do
    sandbox = Sandbox.dir(root)
    layout = root |> Store.root() |> Layout.layout_file()
    File.mkdir_p!(root)
    prune!(root, [sandbox, Sandbox.deps_dir(sandbox), sandbox <> ".json", layout])
  end

  # Removes everything under `dir` except the `kept` paths and the directories above them.
  defp prune!(dir, kept) do
    for name <- File.ls!(dir), path = Path.join(dir, name), path not in kept do
      if Enum.any?(kept, &String.starts_with?(&1, path <> "/")),
        do: prune!(path, kept),
        else: File.rm_rf!(path)
    end

    :ok
  end

  @doc "Makes `root` a git repository with everything committed on `main`."
  @spec commit!(Path.t()) :: :ok
  def commit!(root) do
    File.write!(Path.join(root, ".gitignore"), "/_build/\n/deps/\n")
    git!(root, ["init", "-q", "-b", "main"])
    git!(root, ["add", "."])
    git!(root, ["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "fixture"])
    :ok
  end

  @doc "Runs git in `root`; raises on a non-zero exit."
  @spec git!(Path.t(), [String.t()]) :: String.t()
  def git!(root, args) do
    {out, 0} = System.cmd("git", args, cd: root, stderr_to_stdout: true)
    out
  end
end
