defmodule Juggernaut.Peer.CompileTrace do
  @moduledoc """
  What a worker's test files compile in from the project (design notes §7.3, HOL-183): a
  compiler tracer on while the worker loads them (`Juggernaut.Peer.Boot`).

  Mix compiles the project's files and keeps their graph, which the cache reads in the
  sandbox (`Juggernaut.Schemata.Compile.inputs/3`); test files are compiled only as a
  worker loads them, so no graph has them. A test that builds `%Limit{}` has the struct's
  defaults compiled into it, and one that calls a macro, `use`s a case template, or
  calls a project function in its module body has that code run while it compiles: a
  change there changes what the test does, though neither the test file nor any function
  the job ran changed. The tracer records, per test file, each project module it
  references so:

    * `"compile"`: a macro (remote or imported) and a function called outside any
      function (in the module body, an attribute);
    * `"export"`: a struct expanded anywhere, and a module named outside any function
      (`@subject Mod`);

  a module the file doctests (`doctest Mod`) is a `"doctest"` reference (`doctests/1`), as
  its tests are built from Mod's docs (Mod's file counts whole, with what it compiles in);

  and the external resources of each module it defines. `collected/2` gives them as a
  `Juggernaut.Cache.CompileInputs` graph, by file relative to the root.

  This module runs inside workers and is never mutated.
  """

  @table :juggernaut_compile_trace

  @doc """
  Turns the tracer on for every compile in this VM from now, with nothing recorded yet,
  and returns the tracers that were on, for `stop/1`. The table belongs to the calling
  process (a worker's keeper, which lives as long as the worker).
  """
  @spec start() :: [module()]
  def start do
    if :ets.whereis(@table) == :undefined,
      do: :ets.new(@table, [:named_table, :public, :bag]),
      else: :ets.delete_all_objects(@table)

    tracers = Code.get_compiler_option(:tracers)
    Code.put_compiler_option(:tracers, tracers ++ [__MODULE__])
    tracers
  end

  @doc "Puts back the `tracers` that were on before `start/0`."
  @spec stop([module()]) :: :ok
  def stop(tracers) do
    Code.put_compiler_option(:tracers, tracers)
    :ok
  end

  @doc false
  # The compiler's tracer callback (`Code` tracers): every event, in the compiling process.
  @spec trace(tuple() | atom(), Macro.Env.t()) :: :ok
  def trace({:remote_macro, _meta, module, _name, _arity}, env), do: put(env, module, :compile)
  def trace({:imported_macro, _meta, module, _name, _arity}, env), do: put(env, module, :compile)
  def trace({:struct_expansion, _meta, module, _keys}, env), do: put(env, module, :export)

  def trace({:remote_function, _meta, module, _name, _arity}, %{function: nil} = env),
    do: put(env, module, :compile)

  def trace({:imported_function, _meta, module, _name, _arity}, %{function: nil} = env),
    do: put(env, module, :compile)

  def trace({:alias_reference, _meta, module}, %{function: nil} = env),
    do: put(env, module, :export)

  def trace({:on_module, bytecode, _ignore}, env) do
    with {:ok, {_module, [attributes: attributes]}} <- :beam_lib.chunks(bytecode, [:attributes]),
         [_ | _] = resources <-
           attributes |> Keyword.get_values(:external_resource) |> List.flatten() do
      :ets.insert(@table, {env.file, {:external, Enum.map(resources, &to_string/1)}})
    end

    :ok
  end

  def trace(_event, _env), do: :ok

  @doc """
  Records, for each test of the loaded test `modules` that `doctest Mod` made (ExUnit tags
  it `doctest: Mod`), Mod as a `"doctest"` reference of the test's file: the doctests are
  built from Mod's docs as the file compiles, so any change to Mod's file, a doc example
  included, changes them. The tracer sees only that the file names Mod. A document
  `doctest_file` reads (tagged with its path, which may be built as the file loads) is an
  external resource of the file.
  """
  @spec doctests([module()]) :: :ok
  def doctests(modules) do
    for module <- modules,
        function_exported?(module, :__ex_unit__, 0),
        %ExUnit.Test{tags: %{doctest: doctested, file: file}} <- module.__ex_unit__().tests,
        item <- doctest_item(doctested),
        do: :ets.insert(@table, {file, item})

    :ok
  end

  # `doctest Mod` tags its tests with Mod, `doctest_file` with the document's path, from
  # the directory the file loaded in. A tag a test sets itself (`@tag doctest: 1`) is
  # neither.
  defp doctest_item(doctested) when is_atom(doctested), do: [{:doctest, doctested}]
  defp doctest_item(document) when is_binary(document), do: [{:external, [Path.expand(document)]}]
  defp doctest_item(_other), do: []

  defp put(env, module, kind) when is_atom(module) do
    :ets.insert(@table, {env.file, {kind, module}})
    :ok
  end

  @doc """
  What was traced since `start/0`, for the files under `root`: `graph` (file → the
  source of each referenced module of `sources`, module → source relative to `root`,
  with its kind, `"compile"` over `"doctest"` over `"export"`) and `externals` (file → the
  external resources of its modules, expanded from the current directory and named from
  `root` where they are under it).
  """
  @spec collected(Path.t(), %{module() => String.t()}) :: %{
          graph: %{String.t() => %{String.t() => String.t()}},
          externals: %{String.t() => [String.t()]}
        }
  def collected(root, sources) do
    rows =
      for {file, item} <- :ets.tab2list(@table),
          relative = Path.relative_to(file, root),
          Path.type(relative) == :relative,
          do: {relative, item}

    graph =
      for {file, {kind, module}} <- rows,
          kind in [:compile, :doctest, :export],
          source = Map.get(sources, module),
          source != nil,
          source != file,
          reduce: %{} do
        acc -> Map.update(acc, file, %{source => kind(kind)}, &stronger(&1, source, kind))
      end

    externals =
      for {file, {:external, resources}} <- rows, reduce: %{} do
        acc ->
          named = Enum.map(resources, &named(&1, root))
          Map.update(acc, file, named, &Enum.uniq(&1 ++ named))
      end

    %{graph: graph, externals: externals}
  end

  defp kind(kind), do: Atom.to_string(kind)

  defp stronger(edges, source, :compile), do: Map.put(edges, source, "compile")

  defp stronger(edges, source, :doctest),
    do: Map.update(edges, source, "doctest", &if(&1 == "compile", do: &1, else: "doctest"))

  defp stronger(edges, source, :export), do: Map.put_new(edges, source, "export")

  defp named(resource, root) do
    path = Path.expand(resource)
    relative = Path.relative_to(path, root)
    if Path.type(relative) == :relative, do: relative, else: path
  end

  @doc "Each of `modules` that is loaded, with its source relative to `root`, when under it."
  @spec sources([module()], Path.t()) :: %{module() => String.t()}
  def sources(modules, root) do
    for module <- modules,
        Code.ensure_loaded?(module),
        source = module.module_info(:compile)[:source],
        is_list(source),
        relative = Path.relative_to(List.to_string(source), root),
        Path.type(relative) == :relative,
        into: %{},
        do: {module, relative}
  end
end
