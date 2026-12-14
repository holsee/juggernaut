defmodule Juggernaut.Cache.Surroundings do
  @moduledoc """
  What a source file compiles into its functions from outside them (design notes §7.3,
  HOL-610).

  A footprint hashes the functions a job ran. Part of what they do is compiled in from
  elsewhere in their file and runs in no function of it: the default of a nested struct
  (`%State{}`), the body of a macro, a value another module of the file works out
  (`unquote(Limits.max())`). Neither the function's own hash nor the graph of files
  (`Juggernaut.Cache.CompileInputs`, which has no edge from a file to itself) sees such an
  edit, so each file of a footprint rests on its surroundings too.

  A file that defines more than one module, or any macro, rests on all its code, function
  clauses included, as one module's functions can run while another compiles, in more ways
  than names show. `defimpl`, `defprotocol` and `Module.create` count as modules, also inside
  other code, and so does a module whose name cannot be read.

  In a file of one module and no macro, no function of the file runs while it compiles. It
  rests on its code but the function clauses: the module's context
  (`Juggernaut.Mutator.ModuleScan`), the code outside it, and its documentation attributes.
  Of these, `@derive`, `@behaviour` and the callbacks always count, as they generate code.
  The others (`@doc`, `@spec`, `@type`, ...) count only where code of the module can read
  them: it reads the attribute itself (`def help, do: @moduledoc`), it has a `use` or a
  compile hook, or it reads its own definitions through `Module`. So an edit to a doc mostly
  keeps the cached results. A macro or function of another file that reads them without a
  `use` is not seen, nor is a test that reads the docs of a compiled module
  (`Code.fetch_docs/1`).
  """

  alias Juggernaut.Mutator.ModuleScan

  # Documentation attributes that change nothing in the compiled functions unless read.
  @prose [:doc, :moduledoc, :typedoc, :spec, :type, :typep, :opaque, :impl]
  @hooks [:before_compile, :after_compile, :after_verify, :on_definition, :on_load]
  @modules [:defmodule, :defimpl, :defprotocol]
  @macros [:defmacro, :defmacrop]
  # Functions of `Module` that read no definition of the module being compiled.
  @names [:concat, :safe_concat, :split]

  @doc """
  The code around the functions of `ast`, whose modules are `infos`
  (`Juggernaut.Mutator.ModuleScan.modules/1`): all of it when one of its functions may run
  while it compiles.
  """
  @spec of(Macro.t(), [ModuleScan.info()]) :: [Macro.t()]
  def of(ast, infos) do
    code =
      case {infos, found(ast, &defined/1)} do
        {[info], [_its_defmodule]} ->
          ModuleScan.outside(ast) ++ info.context ++ documentation(info)

        _any_other ->
          [ast]
      end

    Macro.prewalk(code, &unwrap/1)
  end

  # A comment after the last expression of a body can put a block around it.
  defp unwrap({:__block__, _meta, [{_form, _m, _args} = one]}), do: unwrap(one)
  defp unwrap(node), do: node

  # What `node` defines: a module or a macro, in any form that could.
  defp defined({:., _meta, [_target, name]}) when name in @modules or name in @macros, do: [name]

  defp defined({:., _meta, [target, :create]}),
    do: if(elixir_module?(target), do: [:create], else: [])

  defp defined({name, _meta, [_ | _]}) when name in @modules or name in @macros, do: [name]
  defp defined(node), do: if(module_renamed?(node), do: [:create], else: [])

  defp documentation(info) do
    code = [info.context, info.documentation, Enum.map(info.clauses, & &1.node)]
    read = found(code, &read/1)

    if :all in read,
      do: info.documentation,
      else: Enum.reject(info.documentation, &(name(&1) in @prose and name(&1) not in read))
  end

  # The attributes `node` can read: `@doc` with no value reads one, and a `use`, a compile
  # hook and the functions of `Module` may read `:all`.
  defp read({:use, _meta, [_ | _]}), do: [:all]
  defp read({:@, _meta, [{name, _m, context}]}) when is_atom(context), do: [name]
  defp read({:@, _meta, [{name, _m, _value}]}) when name in @hooks, do: [:all]

  defp read({:., _meta, [target, name]}) when name not in @names,
    do: if(elixir_module?(target), do: [:all], else: [])

  defp read(node), do: if(module_renamed?(node), do: [:all], else: [])

  # `alias Module, as: M`, `import Module`: its functions may be called by any name.
  defp module_renamed?({form, _meta, [target | _opts]}) when form in [:alias, :import, :require],
    do: elixir_module?(target)

  defp module_renamed?(_node), do: false

  defp elixir_module?({:__aliases__, _meta, parts}),
    do: parts in [[:Module], [:"Elixir", :Module]]

  defp elixir_module?({:__block__, _meta, [Module]}), do: true
  defp elixir_module?(_node), do: false

  defp name({:@, _meta, [{name, _m, _args}]}), do: name

  defp found(code, names) do
    # juggernaut:ignore[operand_swap] order only: every caller asks what is among the names
    {_code, found} = Macro.prewalk(code, [], fn node, acc -> {node, names.(node) ++ acc} end)
    found
  end
end
