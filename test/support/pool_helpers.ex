defmodule Juggernaut.PoolHelpers do
  @moduledoc """
  Coverage of the worker-side modules in fixture tests. They run in `:peer` nodes, not in
  the test VM: under `mix test --cover`, each worker cover-compiles them in its peer and
  exports its coverage (`Juggernaut.Pool.Worker` `:cover`), and the test module imports
  every export into this VM's cover server when it is done, so the exported
  `cover/default.coverdata` counts what the peers ran.
  """

  @doc "Whether this VM runs under `mix test --cover`."
  @spec cover?() :: boolean()
  def cover?, do: is_pid(Process.whereis(:cover_server))

  @doc "An empty directory for the exports of the test module `name`."
  @spec cover_root!(String.t()) :: Path.t()
  def cover_root!(name) do
    Juggernaut.TestCategory.integration!("Juggernaut.PoolHelpers.cover_root!/1")
    root = Path.join([Mix.Project.build_path(), "fixture_pool_cover", name])
    File.rm_rf!(root)
    File.mkdir_p!(root)
    root
  end

  @doc "Worker options for one pool: a fresh export directory under `root`, when covering."
  @spec cover_opts(Path.t()) :: keyword()
  def cover_opts(root) do
    if cover?() do
      dir = Path.join(root, Integer.to_string(System.unique_integer([:positive])))
      File.mkdir_p!(dir)
      [cover: dir]
    else
      []
    end
  end

  @doc "Imports every export under `root` into this VM's cover server, when covering."
  @spec import_cover(Path.t()) :: :ok
  def import_cover(root) do
    if cover?() do
      for file <- Path.wildcard(Path.join(root, "**/*.coverdata")),
          do: :ok = :cover.import(String.to_charlist(file))
    end

    :ok
  end
end
