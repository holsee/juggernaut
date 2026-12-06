defmodule Juggernaut do
  @moduledoc """
  Fast mutation testing for Elixir.

  Most people run it through `mix juggernaut` and its sibling tasks. The same runs are
  available as functions: `run/1` runs mutation testing and returns the finished
  `Juggernaut.Run`; `check/2` runs named mutants of the latest scored run again. Both
  take the request `Juggernaut.Engine.run/1` documents (the project `:root`, its loaded
  `:config`, and so on) and return `{:error, Juggernaut.Error.t()}` instead of a verdict
  when the run cannot happen. `cache_inputs/1` lists what the project's cached results
  rest on, for a test that checks a file it reads is among them.

  Module docs cite sections of the design notes as "design notes §N": they are
  [docs/DESIGN.md](https://github.com/holsee/juggernaut/blob/main/docs/DESIGN.md) in the
  repository.
  """

  alias Juggernaut.Config
  alias Juggernaut.Engine
  alias Juggernaut.Engine.Checkout
  alias Juggernaut.Engine.Reuse
  alias Mix.Tasks.Juggernaut, as: JuggernautTask

  @version Mix.Project.config()[:version]

  @doc "The version of Juggernaut, as a string."
  @spec version() :: String.t()
  def version, do: @version

  @doc """
  The identity of Juggernaut's code: SHA-256 over the MD5 of each of its modules. It
  changes with any change to Juggernaut's code, where `version/0` changes only with a
  release, so what is keyed on it (the result cache, through the config fingerprint) is
  never reused across a fix that kept the version. A run computes it once, when it loads
  its config.
  """
  @spec code_id() :: String.t()
  def code_id do
    {:ok, modules} = :application.get_key(:juggernaut, :modules)
    code_id(modules)
  end

  @doc false
  @spec code_id([module()]) :: String.t()
  def code_id(modules) do
    md5s = for module <- Enum.sort(modules), do: {module, module.module_info(:md5)}
    :crypto.hash(:sha256, :erlang.term_to_binary(md5s)) |> Base.encode16(case: :lower)
  end

  @doc """
  What the project's cached results rest on besides its code and its tests, as a run
  of `request` would key them (design notes §7.3):

    * `files`: the data files of `cache_inputs`, relative to the root (`../` for one
      outside it) and sorted. With `:tracked`, the documentation is left out but for a
      document a file under `paths` or the test paths names as a string: a change to one
      named by a test file drops the results of that file's tests, and to one named by any
      other file every result. Every file git tracks in a path
      dependency inside the repository counts too, but its documentation and its tests.
      A change to any other file listed drops every cached result;
    * `env`: the `cache_env` names, sorted. A change to one's value drops every cached
      result. The values are not read;
    * `unkeyed`: the path dependencies outside the git repository, which no key covers.

  Not listed, since every cache rests on them whatever the config says: the config
  fingerprint, `mix.lock`, `config/`, `priv/`, the test support and the helper. Nor the
  files compiled into the code and the tests, which each result rests on by itself.

  `request` takes `:root` and `:config` (`Juggernaut.Config.load/2`), and optionally
  `:path_deps`, the directories of the path dependencies, as `mix juggernaut` passes
  them; by default, when `:root` is the current Mix project's, its path dependencies
  (`Mix.Tasks.Juggernaut.path_deps/0`), so a project's own test lists what its runs key
  (review C-5), and none otherwise. A test asserts on it, as in
  `assert "STANDARDS.md" in Juggernaut.cache_inputs(request).files`.
  """
  @spec cache_inputs(%{required(:root) => Path.t(), required(:config) => Config.t()}) :: %{
          files: [String.t()],
          env: [String.t()],
          unkeyed: [String.t()]
        }
  def cache_inputs(request), do: cache_inputs(request, &mix_project/0)

  @doc false
  # `cache_inputs/1` with `project` giving the current Mix project: its file, nil outside
  # one, and a function listing its path dependencies.
  @spec cache_inputs(map(), (-> {Path.t() | nil, (-> [Path.t()])})) :: %{
          files: [String.t()],
          env: [String.t()],
          unkeyed: [String.t()]
        }
  def cache_inputs(%{root: root, config: %Config{} = config} = request, project) do
    request =
      request
      |> Map.put_new(:git, &Checkout.quiet/2)
      |> Map.put_new_lazy(:path_deps, fn -> own_path_deps(root, project.()) end)

    Reuse.cache_inputs(request, Engine.test_paths(config))
  end

  # The path dependencies of the project at `file` when `root` is its directory.
  defp own_path_deps(root, {file, path_deps}) do
    if file != nil and Path.expand(root) == Path.dirname(file), do: path_deps.(), else: []
  end

  defp mix_project, do: {Mix.Project.project_file(), &JuggernautTask.path_deps/0}

  @doc "Runs mutation testing (`Juggernaut.Engine.run/1`)."
  @spec run(Engine.request()) :: {:ok, Juggernaut.Run.t()} | {:error, Juggernaut.Error.t()}
  defdelegate run(request), to: Engine

  @doc "Runs the mutants named by `ids` again now (`Juggernaut.Engine.check/1`)."
  @spec check([String.t()], Engine.request()) ::
          {:ok, %{mutants: [Juggernaut.Mutant.t()], results: map()}}
          | {:error, Juggernaut.Error.t()}
  def check(ids, request) when is_map(request), do: Engine.check(Map.put(request, :ids, ids))
  def check(_ids, request), do: Engine.check(request)
end
