defmodule Juggernaut.SchemataHelpers do
  @moduledoc """
  Metamutants in tests: the inputs `Juggernaut.Schemata` takes for files of a project,
  and a compile that runs in this VM (`Kernel.ParallelCompiler`) shaped like
  `Juggernaut.Schemata.Compile.run/2`, so poison isolation can be tested without Mix.
  """

  alias Juggernaut.Mutator
  alias Juggernaut.Routing
  alias Juggernaut.Schemata.Compile

  @doc """
  Schemata inputs for `files` (relative to `root`), mutated with `config` routing, a file
  per scheduler at once.
  """
  @spec inputs(Path.t(), [String.t()], keyword()) :: [Juggernaut.Schemata.input()]
  def inputs(root, files, config \\ []) do
    opts = %{Mutator.default_opts() | routing: Routing.new(config, false)}

    mutants_by_file =
      files
      |> Task.async_stream(
        fn file ->
          source = File.read!(Path.join(root, file))
          {:ok, result} = Mutator.mutate(file, source, opts)
          {file, source, result.mutants}
        end,
        timeout: :infinity
      )
      |> Enum.map(fn {:ok, input} -> input end)

    ids =
      mutants_by_file
      |> Enum.flat_map(&elem(&1, 2))
      |> Mutator.assign_ids()
      |> Map.new(&{&1.key, &1.id})

    for {file, source, mutants} <- mutants_by_file do
      %{file: file, source: source, mutants: Enum.map(mutants, &%{&1 | id: ids[&1.key]})}
    end
  end

  @doc """
  A compile function for `Juggernaut.Schemata.build/3`: compiles every `lib/**/*.ex` of
  the sandbox in this VM and returns its diagnostics.
  """
  @spec vm_compile() :: (Path.t(), keyword() -> {:ok, map()})
  def vm_compile do
    fn sandbox, _opts ->
      files = Path.wildcard(Path.join(sandbox, "lib/**/*.ex"))
      previous = Code.get_compiler_option(:ignore_module_conflict)
      Code.put_compiler_option(:ignore_module_conflict, true)

      {status, diagnostics} =
        try do
          ExUnit.CaptureIO.with_io(:stderr, fn ->
            Kernel.ParallelCompiler.compile(files, return_diagnostics: true)
          end)
          |> elem(0)
          |> case do
            {:ok, _modules, %{compile_warnings: warnings}} -> {:ok, warnings}
            {:error, errors, %{compile_warnings: warnings}} -> {:error, errors ++ warnings}
          end
        after
          Code.put_compiler_option(:ignore_module_conflict, previous)
        end

      {:ok,
       %{
         status: status,
         diagnostics: Enum.map(diagnostics, &diagnostic(&1, sandbox)),
         verification?: false,
         output: "",
         ms: 0
       }}
    end
  end

  defp diagnostic(diagnostic, sandbox) do
    %{
      file: diagnostic.file |> to_string() |> Path.relative_to(sandbox),
      position: Compile.position(diagnostic.position),
      message: to_string(diagnostic.message),
      severity: diagnostic.severity
    }
  end

  @doc "Copies the fixture project `name` (its lib and mix.exs) into `dir`."
  @spec copy_fixture(String.t(), Path.t()) :: Path.t()
  def copy_fixture(name, dir) do
    Juggernaut.TestCategory.integration!("Juggernaut.SchemataHelpers.copy_fixture/2")
    source = Path.expand("../fixtures/#{name}", __DIR__)
    File.cp_r!(Path.join(source, "lib"), Path.join(dir, "lib"))
    File.cp_r!(Path.join(source, "test"), Path.join(dir, "test"))
    File.cp!(Path.join(source, "mix.exs"), Path.join(dir, "mix.exs"))
    dir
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
