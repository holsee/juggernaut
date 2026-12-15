defmodule Juggernaut.Cache.LoadProof do
  @moduledoc """
  Whether the code a test file runs as it compiles provably stays outside the file
  (HOL-610, round 7d, rule D).

  A test file's load code is everything that runs as it compiles: what lies outside the
  bodies of its tests, setups and function definitions, the names of its tests and
  `describe` blocks included, its attributes, `using` blocks and every `unquote` fragment.
  Listing the ways such code can reach into the file does not end, so the rule is the
  other way round: load code is trusted to stay narrow
  (`Juggernaut.Cache.Surroundings.loads/1`) only when every call in it, and every module a
  `use`, an `import` or a `require` in it names, provably goes to a module outside the
  file. That is a macro or function of `Kernel` or `ExUnit` (or one imported from outside),
  or a module named by an alias that resolves, after `alias` (plain, `as:`, multi-alias, an
  `Elixir.` prefix or an atom, one alias through another), to a module the file does not
  define and that is known to exist: the project's build has it (its code, its test
  support, a dependency: `Juggernaut.Cache.known/1`) or the VM can load it (Elixir, OTP).

  These are not provable, and the file then counts whole:

    * a module the file defines named by an atom (`defmodule :"Elixir.Case"`) or by code
      (`__MODULE__.Helper`);
    * a call to a module the file defines, by any alias, or a `use`, `import` or
      `require` of one;
    * a call to, or a directive of, a module no one knows: a name no alias resolves, or a
      module neither the build nor the VM has (deny by default);
    * a call whose module is a variable or an expression (`__MODULE__` included), an
      anonymous call (`f.(x)`);
    * a call to a function the file defines, and `apply`;
    * a call that makes a module or an atom at run time, or runs code from a string or a
      quoted form (`String.to_atom/1`, `Module.concat/2`, `Function.capture/3`,
      `Code.eval_string/1`, `:erlang.binary_to_atom/2`, `apply/3`).

  Only what runs code counts: a module named as data (`{Mod, :key}`) or a capture
  (`&__MODULE__.f/2`) runs none, and calling it is a call on a value.
  """

  # The definitions whose bodies run only when called: none of them is load code.
  @definitions [:def, :defp, :defmacro, :defmacrop, :defdelegate, :defguard, :defguardp]
  @tests [:test, :property]
  @setups [:setup, :setup_all]
  @directives [:use, :import, :require]
  @dynamic %{
    [:String] => [:to_atom, :to_existing_atom],
    [:List] => [:to_atom, :to_existing_atom],
    [:Module] => [:concat, :safe_concat, :create],
    [:Kernel] => [:apply],
    [:Function] => [:capture],
    [:Code] =>
      [:eval_string, :eval_quoted, :eval_quoted_with_env, :eval_file] ++
        [:compile_string, :compile_quoted, :compile_file, :require_file, :load_file]
  }
  @erlang [:apply, :binary_to_atom, :binary_to_existing_atom] ++
            [:list_to_atom, :list_to_existing_atom]

  @doc """
  Whether every call and module reference in the load code of `ast` (a test file) provably
  goes to a module outside it that `known` knows (`loaded?/1` by default).
  """
  @spec provable?(Macro.t(), (atom() -> boolean())) :: boolean()
  def provable?(ast, known \\ &loaded?/1), do: unprovable(ast, known) == []

  @doc """
  What in the load code of `ast` is not provable, in source order: a function name, the
  alias parts of a module of the file, `{:unknown, parts}` for a module `known` does not
  know, `{:dynamic, fun}` for a call on a value.
  """
  @spec unprovable(Macro.t(), (atom() -> boolean())) :: [term()]
  def unprovable(ast, known \\ &loaded?/1) do
    code = Macro.prewalk(ast, &load_code/1)

    context = %{
      aliases: aliases(code),
      own: own_modules(ast),
      locals: MapSet.new(found(ast, &local_definition/1)),
      known: known
    }

    Enum.reverse(found([code | found(ast, &fragment/1)], &denied(&1, context)))
  end

  @doc """
  Whether the VM can load `module`: one of Elixir, OTP, or the code paths it runs with.
  """
  @spec loaded?(atom()) :: boolean()
  def loaded?(module), do: :code.which(module) != :non_existing

  # Load code: a definition is dropped, a test keeps its name, a setup what it is given but
  # its body, and a module its body (its name is no reference).
  defp load_code({form, _meta, args}) when form in @definitions and is_list(args), do: :ok

  defp load_code({form, meta, [name | _rest]}) when form in @tests, do: {form, meta, [name]}

  defp load_code({form, meta, args}) when form in @setups and is_list(args),
    do: {form, meta, Enum.reject(args, &do_block?/1)}

  defp load_code({:defmodule, meta, [{:__aliases__, _m, parts}, body]}) do
    if Enum.all?(parts, &is_atom/1),
      do: {:defmodule, meta, [:ok, body]},
      else: {:defmodule, meta, [:named_by_code, body]}
  end

  # A capture by name and arity (`&__MODULE__.f/2`) runs nothing; calling it is a call on
  # a value.
  defp load_code({:&, _meta, [{:/, _m, [_callee, _arity]}]}), do: :capture

  # An attribute's name is no call.
  defp load_code({:@, meta, [{name, m, [value]}]}) when is_atom(name),
    do: {:@, meta, [{:__attribute__, m, [value]}]}

  defp load_code(node), do: node

  defp do_block?(args) when is_list(args), do: Enum.any?(args, &match?({_key, _body}, &1))
  defp do_block?(_arg), do: false

  # What an `unquote` or `unquote_splicing` runs, wherever it stands: load code.
  defp fragment({form, _meta, args}) when form in [:unquote, :unquote_splicing] and is_list(args),
    do: [args]

  defp fragment(_node), do: []

  # What makes `node` unprovable: a list naming it, or none. Only what runs code counts: a
  # module named as data (`{Mod, :key}`) or a capture (`&__MODULE__.f/2`) runs none, and a
  # call of it is a call on a value.
  defp denied({:defmodule, _meta, [name | _body]}, _context) when name != :ok,
    do: [:defmodule]

  defp denied({form, _meta, [target | _opts]}, context) when form in @directives,
    do: directed(target, context)

  defp denied({{:., _meta, [target, fun]}, _m, args}, context) when is_list(args),
    do: remote(target, fun, context)

  defp denied({{:., _meta, [_fun]}, _m, args}, _context) when is_list(args), do: [:anonymous]
  defp denied({:apply, _meta, args}, _context) when is_list(args), do: [:apply]

  defp denied({name, _meta, args}, context) when is_atom(name) and is_list(args),
    do: local(name, context)

  defp denied(_node, _context), do: []

  defp local(name, %{locals: locals}), do: if(MapSet.member?(locals, name), do: [name], else: [])

  # The module a `use`, an `import` or a `require` names, a multi-alias as each of its
  # modules: one of the file's runs its code as the file loads.
  defp directed({:__aliases__, _meta, parts}, context), do: module(parts, context)

  defp directed({{:., _meta, [{:__aliases__, _m, base}, :{}]}, _m2, inner}, context),
    do: Enum.flat_map(inner, &directed_in(base, &1, context))

  defp directed({:__block__, _meta, [atom]}, context) when is_atom(atom),
    do: atom_module(atom, context)

  defp directed(target, _context), do: [{:dynamic, target}]

  defp directed_in(base, {:__aliases__, _meta, parts}, context),
    do: module(base ++ parts, context)

  defp directed_in(_base, target, _context), do: [{:dynamic, target}]

  # A call to `target.fun`: its module must resolve to one outside the file that is known,
  # and `fun` must not make a module or an atom, nor run code, at run time. A multi-alias
  # (`Ext.{A, B}`) is read by the `alias` or the directive that holds it.
  defp remote(_target, :{}, _context), do: []

  defp remote({:__aliases__, _meta, parts}, fun, context) do
    case module(parts, context) do
      [] -> if fun in Map.get(@dynamic, resolve(names(parts), context), []), do: [fun], else: []
      unprovable -> unprovable
    end
  end

  defp remote({:__block__, _meta, [atom]}, fun, context) when is_atom(atom),
    do: remote(atom, fun, context)

  defp remote(atom, fun, context) when is_atom(atom) do
    cond do
      elixir_atom?(atom) -> remote_elixir(atom, fun, context)
      atom == :erlang and fun in @erlang -> [fun]
      true -> known(atom, context)
    end
  end

  defp remote(_target, fun, _context), do: [{:dynamic, fun}]

  defp remote_elixir(atom, fun, context) do
    case split(atom) do
      [] -> [{:unknown, atom}]
      parts -> remote({:__aliases__, [], parts}, fun, context)
    end
  end

  defp known(module, %{known: known}),
    do: if(known.(module), do: [], else: [{:unknown, module}])

  # A module named by alias parts: of the file, unknown, or provably outside it.
  defp module(parts, context) do
    if Enum.all?(parts, &is_atom/1),
      do: outside(names(parts), resolve(names(parts), context), context),
      else: [:named_by_code]
  end

  defp outside(named, resolved, context) do
    cond do
      own?(named, context) or own?(resolved, context) -> [resolved]
      resolved != [] and context.known.(Module.concat(resolved)) -> []
      true -> [{:unknown, resolved}]
    end
  end

  defp atom_module(atom, context) do
    cond do
      not elixir_atom?(atom) -> known(atom, context)
      split(atom) == [] -> [{:unknown, atom}]
      true -> module(split(atom), context)
    end
  end

  # The parts of an Elixir module's atom. A part no atom exists for names no module of the
  # file (whose parts are atoms of its code) and none `@dynamic` lists: then none.
  defp split(atom) do
    Enum.map(Module.split(atom), &String.to_existing_atom/1)
  rescue
    ArgumentError -> []
  end

  defp elixir_atom?(atom), do: String.starts_with?(Atom.to_string(atom), "Elixir.")

  defp resolve([head | rest] = parts, %{aliases: aliases}) do
    case aliases do
      %{^head => base} -> base ++ rest
      _none -> parts
    end
  end

  defp resolve([], _context), do: []

  # Whether `parts` names a module the file defines: by its full name, or by the end of it,
  # as a module nested in another is named where it is aliased.
  defp own?([], _context), do: false
  defp own?(parts, %{own: own}), do: Enum.any?(own, &(Enum.take(&1, -length(parts)) == parts))

  # Each alias of the load code in source order, each resolved through those before it.
  defp aliases(code) do
    code
    |> found(&alias_form/1)
    |> Enum.reverse()
    |> Enum.reduce(%{}, fn node, aliases ->
      for {name, target} <- aliased(node), into: aliases do
        {name, resolve(target, %{aliases: aliases})}
      end
    end)
  end

  defp alias_form({:alias, _meta, [_target | _opts]} = node), do: [node]
  defp alias_form(_node), do: []

  defp aliased({:alias, _meta, [{{:., _m, [{:__aliases__, _m2, base}, :{}]}, _m3, inner}]}),
    do: for({:__aliases__, _m4, parts} <- inner, do: {List.last(parts), names(base ++ parts)})

  defp aliased({:alias, _meta, [target]}), do: aliased_as(target(target), nil)

  defp aliased({:alias, _meta, [target, opts]}) when is_list(opts),
    do: aliased_as(target(target), as(opts))

  defp aliased(_node), do: []

  # An alias names a module by alias parts or by its atom (`alias :"Elixir.A.B", as: C`).
  defp target({:__aliases__, _meta, parts}), do: names(parts)

  defp target({:__block__, _meta, [atom]}) when is_atom(atom),
    do: if(elixir_atom?(atom), do: split(atom), else: [])

  defp target(_node), do: []

  defp as(opts) do
    case for({key, {:__aliases__, _m, [as]}} <- opts, literal(key) == :as, do: as) do
      [as] -> as
      [] -> nil
    end
  end

  defp aliased_as([], _as), do: []
  defp aliased_as(parts, nil), do: [{List.last(parts), parts}]
  defp aliased_as(parts, as), do: [{as, parts}]

  defp literal({:__block__, _meta, [value]}), do: value
  defp literal(value), do: value

  # Alias parts as atoms, without a leading `Elixir`.
  defp names(parts) do
    case Enum.filter(parts, &is_atom/1) do
      [:"Elixir" | rest] -> rest
      atoms -> atoms
    end
  end

  defp own_modules(ast) do
    {_ast, {_scope, names}} =
      Macro.traverse(ast, {[], []}, &enter/2, &leave/2)

    names
  end

  defp enter({:defmodule, _meta, [{:__aliases__, _m, parts} | _body]} = node, {scope, names}) do
    name = List.first(scope, []) ++ names(parts)
    {node, {[name | scope], [name | names]}}
  end

  defp enter(node, acc), do: {node, acc}

  defp leave(
         {:defmodule, _meta, [{:__aliases__, _m, _parts} | _body]} = node,
         {[_ | scope], names}
       ),
       do: {node, {scope, names}}

  defp leave(node, acc), do: {node, acc}

  defp local_definition({form, _meta, [{:when, _m, [head | _guards]} | _rest]})
       when form in @definitions,
       do: local_definition({form, [], [head]})

  defp local_definition({form, _meta, [{name, _m, _args} | _rest]})
       when form in @definitions and is_atom(name),
       do: [name]

  defp local_definition(_node), do: []

  defp found(code, names) do
    {_code, found} = Macro.prewalk(code, [], fn node, acc -> {node, names.(node) ++ acc} end)
    found
  end
end
