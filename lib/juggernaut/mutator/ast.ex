defmodule Juggernaut.Mutator.AST do
  @moduledoc """
  Helpers over Sourceror's AST (`docs/dependencies/sourceror.md`).

  Sourceror wraps every literal in a one-element `:__block__` (`1` is
  `{:__block__, [token: "1", ...], [1]}`); a two-element tuple is wrapped the same way.
  These helpers build and read such literals, resolve aliases, compare nodes without
  their metadata and render a node back to source.
  """

  @doc "A literal node, wrapped as Sourceror wraps literals."
  @spec literal(term()) :: Macro.t()
  def literal(value), do: {:__block__, [], [value]}

  @doc "The value of a wrapped literal, or `:error` for any other node."
  @spec literal_value(Macro.t()) :: {:ok, term()} | :error
  def literal_value({:__block__, _meta, [value]}) when not is_tuple(value), do: {:ok, value}
  def literal_value(_node), do: :error

  @doc "Whether `node` is a wrapped literal for which `guard` holds."
  @spec literal?(Macro.t(), (term() -> boolean())) :: boolean()
  def literal?(node, guard) do
    case literal_value(node) do
      {:ok, value} -> guard.(value)
      :error -> false
    end
  end

  @doc "Whether `node` is a variable (any name, `_` included)."
  @spec var?(Macro.t()) :: boolean()
  def var?({name, meta, context}) when is_atom(name) and is_list(meta) and is_atom(context),
    do: true

  def var?(_node), do: false

  @doc "Whether `node` is a variable whose name does not start with `_`."
  @spec named_var?(Macro.t()) :: boolean()
  def named_var?({name, _meta, _context} = node) do
    var?(node) and not String.starts_with?(Atom.to_string(name), "_")
  end

  def named_var?(_node), do: false

  @doc "The elements of a tuple literal (`{a, b}` or `{a, b, c}`), or `:error`."
  @spec tuple_elements(Macro.t()) :: {:ok, [Macro.t()]} | :error
  def tuple_elements({:__block__, _meta, [{left, right}]}), do: {:ok, [left, right]}
  def tuple_elements({:{}, _meta, elements}) when is_list(elements), do: {:ok, elements}
  def tuple_elements(_node), do: :error

  @doc "A tuple node of `elements`, keeping the metadata of `original` when given."
  @spec tuple([Macro.t()], keyword()) :: Macro.t()
  def tuple(elements, meta \\ [])
  def tuple([left, right], meta), do: {:__block__, meta, [{left, right}]}
  def tuple(elements, meta), do: {:{}, meta, elements}

  @doc "The elements of a list literal, or `:error`."
  @spec list_elements(Macro.t()) :: {:ok, [Macro.t()]} | :error
  def list_elements({:__block__, _meta, [elements]}) when is_list(elements), do: {:ok, elements}
  def list_elements(_node), do: :error

  @doc "The module an `__aliases__` node names, with the module's aliases expanded."
  @spec alias_module(Macro.t(), %{[atom()] => module()}, module() | nil) ::
          {:ok, module()} | :error
  def alias_module({:__aliases__, _meta, [first | rest] = segments}, aliases, _current)
      when is_atom(first) do
    if Enum.all?(segments, &is_atom/1) do
      {:ok, expand(aliases, first, rest)}
    else
      :error
    end
  end

  def alias_module({:__MODULE__, _meta, context}, _aliases, current)
      when is_atom(context) and current != nil,
      do: {:ok, current}

  def alias_module(_node, _aliases, _current), do: :error

  defp expand(aliases, first, rest) do
    case Map.fetch(aliases, [first]) do
      {:ok, module} -> Module.concat([module | rest])
      :error -> Module.concat([first | rest])
    end
  end

  @doc "`node` with all metadata removed, for structural comparison."
  @spec bare(Macro.t()) :: Macro.t()
  def bare(node) do
    Macro.prewalk(node, fn
      {form, meta, args} when is_list(meta) -> {form, [], args}
      other -> other
    end)
  end

  @doc "Whether two nodes are equal apart from metadata."
  @spec same?(Macro.t(), Macro.t()) :: boolean()
  def same?(left, right), do: bare(left) == bare(right)

  @doc "`node` without comment metadata, so rendering never re-emits comments."
  @spec strip_comments(Macro.t()) :: Macro.t()
  def strip_comments(node) do
    Macro.prewalk(node, fn
      {form, meta, args} when is_list(meta) ->
        {form, Keyword.drop(meta, [:leading_comments, :trailing_comments]), args}

      other ->
        other
    end)
  end

  @doc """
  Renders `node` to source with the Elixir formatter, without reading the project's
  `.formatter.exs` and without comments.
  """
  @spec render(Macro.t()) :: String.t()
  def render(node) do
    node
    |> strip_comments()
    |> Sourceror.to_string(locals_without_parens: [])
  end
end
