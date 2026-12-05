defmodule Juggernaut.Example do
  @moduledoc """
  The example projects under `test/fixtures/examples/` (HOL-203): small real projects in
  the shapes users have (a library, a Phoenix-style app with Ecto, a project in a
  subdirectory of its repository, ...), each run end to end by a module under
  `test/examples/` that pins its verdict and counts. Every wrong PASS found outside gets
  an example here.

  `copy!/2` copies an example, whole, to a fresh directory under the build path (as
  `Juggernaut.FixtureProject` does, keeping the last copy's sandbox mirror), points each
  of its `mix.exs` files at this checkout of Juggernaut, gives each project this
  checkout's `mix.lock` unless it has its own, and commits it all to a git repository of
  its own on `main`. `run/3` runs a task on it in this VM, as `mix` would.
  """

  alias Juggernaut.Acceptance
  alias Juggernaut.FixtureProject
  alias Juggernaut.Store
  alias Juggernaut.Store.Runs

  @repo Path.expand("../..", __DIR__)
  @examples Path.join(@repo, "test/fixtures/examples")

  # The Juggernaut dependency of an example's mix.exs: a relative path to this checkout.
  @juggernaut_dep ~r/\{:juggernaut, path: "(?:\.\.\/)*\.\."/

  @doc """
  Copies the example `name` to a fresh `example_<as>` (`FixtureProject.path/1`) and
  commits it; returns the repository's root. `files` (path to content) are written over
  the copy before the commit, for a variant of an example.
  """
  @spec copy!(String.t(), keyword()) :: Path.t()
  def copy!(name, opts \\ []) do
    Juggernaut.TestCategory.integration!("Juggernaut.Example.copy!/2")
    source = Path.join(@examples, name)
    true = File.dir?(source)
    root = FixtureProject.path("example_" <> Keyword.get(opts, :as, name))
    FixtureProject.clear!(root)
    File.cp_r!(source, root)

    for mix <- Path.wildcard(Path.join(root, "**/mix.exs")) do
      text = File.read!(mix)

      File.write!(
        mix,
        Regex.replace(@juggernaut_dep, text, ~s({:juggernaut, path: #{inspect(@repo)}))
      )

      lock = Path.join(Path.dirname(mix), "mix.lock")
      unless File.exists?(lock), do: File.cp!(Path.join(@repo, "mix.lock"), lock)
    end

    for {path, content} <- Keyword.get(opts, :files, []), do: write!(root, path, content)
    FixtureProject.commit!(root)
    root
  end

  @doc "Writes `content` to `path` under `root`, making its directory."
  @spec write!(Path.t(), Path.t(), iodata()) :: :ok
  def write!(root, path, content) do
    path = Path.join(root, path)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
  end

  @doc "Commits everything under `root` with `message`."
  @spec commit!(Path.t(), String.t()) :: :ok
  def commit!(root, message) do
    FixtureProject.git!(root, ["add", "-A"])

    FixtureProject.git!(root, [
      "-c",
      "user.name=t",
      "-c",
      "user.email=t@t",
      "commit",
      "-qm",
      message
    ])

    :ok
  end

  @doc """
  The task context for the project at `root` (`Juggernaut.Acceptance.ctx/2`), with the
  dependencies in `:deps_path` (this project's by default) and the project's own path
  dependencies in `:path_deps`. The task runs in this VM, so without `:path_deps` it would
  read the path dependencies of the current Mix project, Juggernaut's, not the example's.
  """
  @spec ctx(Path.t(), keyword()) :: map()
  def ctx(root, opts \\ []) do
    ctx = Acceptance.ctx(root, opts)
    Map.put(ctx, :path_deps, Keyword.get(opts, :path_deps, []))
  end

  @doc """
  Fetches the Hex dependencies of the project at `root` into a directory of their own under
  the build path, and returns it. They come from the Hex cache when it has them (the dev
  image, which has no network), else from Hex (CI).
  """
  @spec deps!(Path.t(), String.t()) :: Path.t()
  def deps!(root, name) do
    deps = FixtureProject.path("example_deps/" <> name)
    env = [{"MIX_ENV", "test"}, {"MIX_DEPS_PATH", deps}]

    {output, status} =
      case System.cmd("mix", ["deps.get"],
             cd: root,
             stderr_to_stdout: true,
             env: [{"HEX_OFFLINE", "1"} | env]
           ) do
        {_output, 0} = done -> done
        _offline -> System.cmd("mix", ["deps.get"], cd: root, stderr_to_stdout: true, env: env)
      end

    if status != 0, do: raise("mix deps.get failed in #{root}:\n#{output}")
    deps
  end

  @doc """
  The mutants of the `n`-th newest run recorded at `root` (0, the newest): id to
  `{status, kill kind}`.
  """
  @spec recorded(Path.t(), non_neg_integer()) :: %{String.t() => {atom(), atom() | nil}}
  def recorded(root, n \\ 0) do
    {:ok, run} = Runs.load(Store.root(root), {:latest, n})
    Map.new(run.results, fn {id, result} -> {id, {result.status, result.kill_kind}} end)
  end

  @doc "The mutants of the newest run recorded at `root`, with their results."
  @spec mutants(Path.t()) :: [{Juggernaut.Mutant.t(), Juggernaut.Result.t() | nil}]
  def mutants(root) do
    {:ok, run} = Runs.load(Store.root(root), {:latest, 0})
    Enum.map(run.mutants, &{&1, run.results[&1.id]})
  end

  @doc """
  Runs `mix juggernaut` with `argv` on the project of `ctx` in this VM; returns its exit
  `code`, the agent `document` (decoded, `nil` when it printed none), and the `stdout` and
  `stderr` lines.
  """
  @spec run(map(), [String.t()]) :: %{
          code: 0..3,
          document: map() | nil,
          stdout: [String.t()],
          stderr: [String.t()]
        }
  def run(ctx, argv) do
    Mix.shell(Mix.Shell.Process)

    {code, out, err} =
      Acceptance.run(Mix.Tasks.Juggernaut, argv ++ ~w(--format agent --no-server), ctx)

    document = with [text] <- out, {:ok, doc} <- Jason.decode(text), do: doc, else: (_ -> nil)
    %{code: code, document: document, stdout: out, stderr: err}
  after
    Mix.shell(Mix.Shell.IO)
  end
end
