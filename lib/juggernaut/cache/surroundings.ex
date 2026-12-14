defmodule Juggernaut.Cache.Surroundings do
  @moduledoc """
  What a source file compiles into its functions from outside them (design notes §7.3,
  HOL-610).

  A footprint hashes the functions a job ran. Part of what they do is compiled in from
  elsewhere in their file and runs in no function of it: the default of a nested struct
  (`%State{}`), the body of a macro, an attribute worked out by another module of
  the file. Neither the function's own hash nor the graph of files
  (`Juggernaut.Cache.CompileInputs`, which has no edge from a file to itself) sees such an
  edit, so each file of a footprint rests on its surroundings too.

  They are all the code of the file but its function clauses: the context of every module
  (`Juggernaut.Mutator.ModuleScan`), its documentation attributes as below, and the code
  outside any module read as such. Two kinds of file rest on their whole content instead
  (`:whole`), since code in their function clauses runs while they compile: a file that
  defines a macro, and one where code outside the functions names another module of the
  file (`@limit Limits.max()`).

  Of the documentation attributes, `@derive`, `@behaviour` and the callbacks always count,
  as they generate code. The others (`@doc`, `@spec`, `@type`, ...) count only where code of
  the module can read them: it reads the attribute itself (`def help, do: @moduledoc`), or
  it has a `use` or a compile hook. So an edit to a doc mostly keeps the cached results. A
  test that reads the docs of a compiled module (`Code.fetch_docs/1`) is not seen.
  """

  alias Juggernaut.Mutator.ModuleScan

  # Documentation attributes that change nothing in the compiled functions unless read.
  @prose [:doc, :moduledoc, :typedoc, :spec, :type, :typep, :opaque, :impl]
  @hooks [:before_compile, :after_compile, :after_verify, :on_definition, :on_load]

  @doc """
  The code around the functions of `ast`, whose modules are `infos`
  (`Juggernaut.Mutator.ModuleScan.modules/1`), or `:whole` when the file's functions run
  while it compiles.
  """
  @spec of(Macro.t(), [ModuleScan.info()]) :: {:ok, [term()]} | :whole
  def of(ast, infos) do
    if Enum.any?(infos, &macro?/1) or names_sibling?(infos),
      do: :whole,
      else: {:ok, [ModuleScan.outside(ast) | Enum.map(infos, &around/1)]}
  end

  # A macro among the clauses, or in the context: one with a computed name.
  defp macro?(info) do
    [info.context, Enum.map(info.clauses, & &1.node)]
    |> nodes(fn
      {form, _meta, _args} when form in [:defmacro, :defmacrop] -> [form]
      _other -> []
    end)
    |> Enum.any?()
  end

  # Lists, not a triple, which is a node of the AST, with metadata, to whoever walks it.
  defp around(info), do: [info.module, info.context, documentation(info)]

  defp documentation(info) do
    read = if hooked?(info), do: @prose, else: read(info)
    Enum.reject(info.documentation, &(name(&1) in @prose and name(&1) not in read))
  end

  defp hooked?(info) do
    Enum.any?(info.context, fn
      {:use, _meta, _args} -> true
      {:@, _meta, [{name, _m, _args}]} -> name in @hooks
      _other -> false
    end)
  end

  # The attributes the module's code reads: `@doc`, with no value.
  defp read(info) do
    nodes([info.context, info.documentation, Enum.map(info.clauses, & &1.node)], fn
      {:@, _meta, [{name, _m, context}]} when is_atom(context) -> [name]
      _other -> []
    end)
  end

  defp name({:@, _meta, [{name, _m, _args}]}), do: name

  # Whether code outside the functions of a module names another module of the file. Only
  # the last part of the name is compared, as an `alias`, a nested module's short name or
  # `__MODULE__.Foo` may all stand for it: a name that only looks alike costs a cached
  # result, never a stale one.
  defp names_sibling?(infos) do
    Enum.any?(infos, fn info ->
      siblings = for other <- infos, other.module != info.module, do: last(other.module)
      renamed = for {[name], module} <- info.aliases, last(module) in siblings, do: name

      info.context
      |> Enum.reject(&match?({form, _meta, _args} when form in [:alias, :require], &1))
      |> nodes(fn
        {:__aliases__, _meta, parts} -> [List.last(parts)]
        _other -> []
      end)
      |> Enum.any?(&(&1 in siblings or &1 in renamed))
    end)
  end

  defp last(module), do: module |> Module.split() |> List.last() |> String.to_existing_atom()

  defp nodes(code, found) do
    # juggernaut:ignore[operand_swap] order only: every caller asks what is among the names
    {_code, names} = Macro.prewalk(code, [], fn node, acc -> {node, found.(node) ++ acc} end)
    names
  end
end
