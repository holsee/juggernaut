defmodule Juggernaut.Cache.LoadProof do
  @moduledoc """
  Whether the code a test file runs as it compiles provably stays outside the file
  (HOL-610, round 7d, rule D).

  A test file's load code is everything that runs as it compiles: what lies outside the
  bodies of its tests, setups and function definitions, the names of its tests and
  `describe` blocks included, what a setup is given, its attributes, the options of a
  `defdelegate`, `using` blocks and every `unquote` fragment out of a `quote`.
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
      `Code.eval_string/1`, `:erlang.binary_to_atom/2`, `apply/3`);
    * any mention of a module or a function the file defines, whatever runs it (round 7e,
      rule N, checked before whether a call resolves outside): as data (`{Own, :f}`,
      `Task.async(Own, :f, [])`, `:"Elixir.Own"`), as a capture (`&Own.f/1`,
      `&__MODULE__.f/1`, `&f/1`) or as `__MODULE__`, but the module being compiled given
      to a function of `Module` (`Module.put_attribute(__MODULE__, ...)`), which has no
      function to call yet;
    * an alias name bound more than once, an alias of a name made by code (`alias
      __MODULE__, as: M`), and an `alias` or a `require` given `as:` twice.

  A field of a variable or an attribute (`c.n`, `@cfg.t`) is data, not a call.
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
    aliases = aliases(code)

    context = %{
      aliases: aliases,
      own: own_modules(ast, aliases),
      locals: MapSet.new(found(ast, &local_definition/1)),
      known: known
    }

    checked = Macro.prewalk([code | fragments(ast)], &unaliased/1)

    Enum.uniq(
      rebound(code) ++ found(code, &twice/1) ++ Enum.reverse(found(checked, &denied(&1, context)))
    )
  end

  @doc """
  Whether the VM can load `module`: one of Elixir, OTP, or the code paths it runs with.
  """
  @spec loaded?(atom()) :: boolean()
  def loaded?(module), do: :code.which(module) != :non_existing

  # Load code: a definition is dropped but the options of a `defdelegate`, which run as the
  # file compiles; a test keeps its name, a setup what it is given but its body, and a
  # module its body (its name is no reference).
  defp load_code({:defdelegate, meta, [_head, opts]}), do: {:__defdelegate__, meta, [opts]}
  defp load_code({form, _meta, args}) when form in @definitions and is_list(args), do: :ok

  defp load_code({form, meta, [name | _rest]}) when form in @tests, do: {form, meta, [name]}

  defp load_code({form, meta, args}) when form in @setups and is_list(args),
    do: {form, meta, Enum.reject(args, &do_block?/1)}

  defp load_code({:defmodule, meta, [{:__aliases__, _m, parts}, body]}) do
    if Enum.all?(parts, &is_atom/1),
      do: {:defmodule, meta, [:ok, body]},
      else: {:defmodule, meta, [:named_by_code, body]}
  end

  # `__MODULE__` given to a function of `Module` as the module to work on: a module being
  # compiled has no function to call yet, and the attribute rules of
  # `Juggernaut.Cache.Surroundings` read what such a call does.
  defp load_code({{:., _m, [{:__aliases__, _a, [:Module]}, _fun]} = dot, meta, [first | rest]})
       when elem(first, 0) == :__MODULE__,
       do: {dot, meta, [:module_itself | rest]}

  # An attribute's name is no call.
  defp load_code({:@, meta, [{name, m, [value]}]}) when is_atom(name),
    do: {:@, meta, [{:__attribute__, m, [value]}]}

  defp load_code(node), do: node

  defp do_block?(args) when is_list(args), do: Enum.any?(args, &do_pair?/1)
  defp do_block?(_arg), do: false

  defp do_pair?({{:__block__, _meta, [:do]}, _body}), do: true
  defp do_pair?(_node), do: false

  # What an `unquote` or `unquote_splicing` runs, wherever it stands but in a `quote`
  # (which load code holds whole, should it run one): load code.
  defp fragment({form, _meta, args}) when form in [:unquote, :unquote_splicing] and is_list(args),
    do: [args]

  defp fragment(_node), do: []

  @doc """
  The `unquote` and `unquote_splicing` fragments of `ast`, each its list of arguments: all
  that run as the file compiles, as none in a `quote` does.
  """
  @spec fragments(Macro.t()) :: [[Macro.t()]]
  def fragments(ast),
    do: ast |> Macro.prewalk(&unquoted/1) |> found(&fragment/1) |> Enum.reverse()

  defp unquoted({:quote, _meta, args}) when is_list(args), do: :ok
  defp unquoted(node), do: node

  # An `alias` runs nothing, so its target is no mention; one named by code
  # (`alias __MODULE__, as: M`) cannot be followed.
  defp unaliased({:alias, meta, [target | opts]}),
    do: {:alias, meta, [if(plain_target?(target), do: :ok, else: :alias_by_code) | opts]}

  defp unaliased(node), do: node

  defp plain_target?({:__aliases__, _meta, parts}), do: Enum.all?(parts, &is_atom/1)
  defp plain_target?({:__block__, _meta, [atom]}), do: is_atom(atom)

  defp plain_target?({{:., _meta, [base, :{}]}, _m, inner}),
    do: Enum.all?([base | inner], &plain_target?/1)

  defp plain_target?(_target), do: false

  # An alias name bound to more than one module: which binding a name meets depends on
  # scope and order.
  defp rebound(code) do
    bound =
      for node <- found(code, &alias_form/1), binding <- aliased(node), uniq: true, do: binding

    names = Enum.map(bound, &elem(&1, 0))
    for name <- Enum.uniq(names -- Enum.uniq(names)), do: {:rebound, name}
  end

  # What makes `node` unprovable: a list naming it, or none. Any mention of a module or a
  # function the file defines counts, a call or data (`{Own, :f}`, `&Own.f/1`, `&f/1`,
  # `__MODULE__`), checked before whether a call resolves outside (rule N).
  defp denied({:defmodule, _meta, [name | _body]}, _context) when name != :ok,
    do: [:defmodule]

  defp denied({:alias, _meta, [:alias_by_code | _opts]}, _context), do: [:alias_by_code]

  defp denied({form, _meta, [target | _opts]}, context) when form in @directives,
    do: directed(target, context)

  # A field of a variable or an attribute (`c.n`, `@cfg.t`) is data, not a call.
  defp denied({{:., _meta, [{name, _m, var}, field]}, meta, []}, _context)
       when is_atom(name) and is_atom(var) and name != :__MODULE__,
       do: field(meta, field)

  defp denied({{:., _meta, [{:@, _m, [{name, _m2, var}]}, field]}, meta, []}, _context)
       when is_atom(name) and is_atom(var),
       do: field(meta, field)

  defp denied({{:., _meta, [target, fun]}, _m, args}, context) when is_list(args),
    do: remote(target, fun, context)

  defp denied({{:., _meta, [_fun]}, _m, args}, _context) when is_list(args), do: [:anonymous]
  defp denied({:apply, _meta, args}, _context) when is_list(args), do: [:apply]
  defp denied(node, context), do: mentioned(node, context)

  # A name of the file in any other form: a local capture or call, `__MODULE__`, an alias
  # or an atom of one of its modules.
  defp mentioned({:&, _meta, [{:/, _m, [{name, _m2, var}, _arity]}]}, context)
       when is_atom(name) and is_atom(var),
       do: local(name, context)

  defp mentioned({:__MODULE__, _meta, var}, _context) when is_atom(var), do: [:__MODULE__]
  defp mentioned({:__aliases__, _meta, parts}, context), do: mention(parts, context)

  defp mentioned({:__block__, _meta, [atom]}, context) when is_atom(atom),
    do: if(elixir_atom?(atom), do: mention(split(atom), context), else: [])

  defp mentioned({name, _meta, args}, context) when is_atom(name) and is_list(args),
    do: local(name, context)

  defp mentioned(_node, _context), do: []

  defp field(meta, field), do: if(meta[:no_parens], do: [], else: [{:dynamic, field}])

  # A module named in load code, called or not: one of the file's counts (rule N).
  defp mention(parts, context) do
    if Enum.all?(parts, &is_atom/1) do
      resolved = resolve(names(parts), context)
      if own?(names(parts), context) or own?(resolved, context), do: [resolved], else: []
    else
      [:named_by_code]
    end
  end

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

  # `require A, as: B` aliases too.
  defp alias_form({:require, meta, [target, opts]}) when is_list(opts),
    do: if(as(opts), do: [{:alias, meta, [target, opts]}], else: [])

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

  # The name an `as:` gives; the first, should there be more (`twice/1` denies those).
  defp as(opts) do
    case for({key, {:__aliases__, _m, [as]}} <- opts, literal(key) == :as, do: as) do
      [as | _more] -> as
      [] -> nil
    end
  end

  # An `alias` or a `require` given `as:` twice, which Elixir compiles: which name it binds
  # is not followed (round 7e follow-up).
  defp twice({form, _meta, [_target, opts]}) when form in [:alias, :require] and is_list(opts),
    do: if(Enum.count(opts, &as_option?/1) > 1, do: [{:twice_as, form}], else: [])

  defp twice(_node), do: []

  defp as_option?({key, _value}), do: literal(key) == :as
  defp as_option?(_option), do: false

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

  # The modules the file defines: each by its name in its scope, by that name after the
  # file's aliases (`alias A.Support, as: S` then `defmodule S.A` defines `A.Support.A`),
  # and by its atom (`defmodule :"Elixir.A.Case"`).
  defp own_modules(ast, aliases) do
    {_ast, {_scope, names}} =
      Macro.traverse(ast, {[], []}, &enter(&1, &2, aliases), &leave/2)

    Enum.uniq(names)
  end

  defp enter({:defmodule, _meta, [name | _body]} = node, {scope, names}, aliases) do
    defined = defined_names(name, List.first(scope, []), aliases)
    {node, {[List.first(defined, List.first(scope, [])) | scope], defined ++ names}}
  end

  defp enter(node, acc, _aliases), do: {node, acc}

  defp defined_names({:__aliases__, _meta, parts}, outer, aliases) do
    if Enum.all?(parts, &is_atom/1),
      do: [outer ++ names(parts), resolve(names(parts), %{aliases: aliases})],
      else: []
  end

  defp defined_names({:__block__, _meta, [atom]}, _outer, _aliases) when is_atom(atom),
    do: if(elixir_atom?(atom), do: [split(atom)], else: [])

  defp defined_names(_name, _outer, _aliases), do: []

  defp leave({:defmodule, _meta, [_name | _body]} = node, {[_ | scope], names}),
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
