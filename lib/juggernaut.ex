defmodule Juggernaut do
  @moduledoc """
  Fast mutation testing for Elixir.

  Most people run it through `mix juggernaut` and its sibling tasks. The same runs are
  available as functions: `run/1` runs mutation testing and returns the finished
  `Juggernaut.Run`; `check/2` runs named mutants of the latest scored run again. Both
  take the request `Juggernaut.Engine.run/1` documents (the project `:root`, its loaded
  `:config`, and so on) and return `{:error, Juggernaut.Error.t()}` instead of a verdict
  when the run cannot happen.

  Module docs cite sections of the design notes as "design notes §N": they are
  [docs/DESIGN.md](https://github.com/holsee/juggernaut/blob/main/docs/DESIGN.md) in the
  repository.
  """

  alias Juggernaut.Engine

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
