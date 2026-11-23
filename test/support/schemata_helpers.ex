defmodule Juggernaut.SchemataHelpers do
  @moduledoc """
  Metamutants in tests: the inputs `Juggernaut.Schemata` takes for files of a project,
  and unloading the modules a test compiled.
  """

  alias Juggernaut.Mutator
  alias Juggernaut.Routing

  @doc "Schemata inputs for `files` (relative to `root`), mutated with `config` routing."
  @spec inputs(Path.t(), [String.t()], keyword()) :: [Juggernaut.Schemata.input()]
  def inputs(root, files, config \\ []) do
    opts = %{Mutator.default_opts() | routing: Routing.new(config, false)}

    mutants_by_file =
      for file <- files do
        source = File.read!(Path.join(root, file))
        {:ok, result} = Mutator.mutate(file, source, opts)
        {file, source, result.mutants}
      end

    ids =
      mutants_by_file
      |> Enum.flat_map(&elem(&1, 2))
      |> Mutator.assign_ids()
      |> Map.new(&{&1.key, &1.id})

    for {file, source, mutants} <- mutants_by_file do
      %{file: file, source: source, mutants: Enum.map(mutants, &%{&1 | id: ids[&1.key]})}
    end
  end

  @doc "Removes `modules` from the VM."
  @spec unload([module()]) :: :ok
  def unload(modules) do
    Enum.each(modules, fn module ->
      :code.purge(module)
      :code.delete(module)
      :code.purge(module)
    end)
  end
end
