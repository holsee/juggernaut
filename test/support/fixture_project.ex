defmodule Juggernaut.FixtureProject do
  @moduledoc """
  Copies of the fixture projects under `test/fixtures/` for end-to-end tests: the copy
  lives under the build path (so each checkout's copies are its own), depends on this
  checkout of Juggernaut by absolute path and uses its `mix.lock`; with `git: true` it is
  a git repository with one commit on `main`.
  """

  @repo Path.expand("../..", __DIR__)

  @doc "Copies `fixture` to a fresh `<build>/fixture_<name>` and returns its root."
  @spec copy!(String.t(), String.t(), keyword()) :: Path.t()
  def copy!(fixture, name, opts \\ []) do
    Juggernaut.TestCategory.integration!("Juggernaut.FixtureProject.copy!/3")
    source = Path.join([@repo, "test", "fixtures", fixture])
    root = Path.join(Mix.Project.build_path(), "fixture_" <> name)
    File.rm_rf!(root)
    File.mkdir_p!(root)

    for entry <- ~w(lib test config priv mix.exs .juggernaut.exs .formatter.exs),
        File.exists?(Path.join(source, entry)),
        do: File.cp_r!(Path.join(source, entry), Path.join(root, entry))

    mix = root |> Path.join("mix.exs") |> File.read!()
    File.write!(Path.join(root, "mix.exs"), String.replace(mix, ~s("../../.."), inspect(@repo)))

    unless File.exists?(Path.join(source, "mix.lock")),
      do: File.cp!(Path.join(@repo, "mix.lock"), Path.join(root, "mix.lock"))

    if File.exists?(Path.join(source, "mix.lock")),
      do: File.cp!(Path.join(source, "mix.lock"), Path.join(root, "mix.lock"))

    if Keyword.get(opts, :git, false), do: commit!(root)
    root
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
