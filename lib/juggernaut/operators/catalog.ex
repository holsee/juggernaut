defmodule Juggernaut.Operators.Catalog do
  @moduledoc """
  The names and categories of the 47 operator families, as Mutare 0.5.1 names them
  (`docs/research/mutare-operators.md`).

  This is the vocabulary `.juggernaut.exs` `operators:` and ignore filters are checked
  against. The operator implementations (slice E2) register under exactly these names.
  """

  @families [
    arithmetic: :operator,
    operand_swap: :operator,
    bitwise: :operator,
    relational: :operator,
    strict_equality: :operator,
    logical: :operator,
    conditional: :condition,
    if_condition: :condition,
    integer: :literal,
    boolean: :literal,
    float: :literal,
    string: :literal,
    string_sigil: :literal,
    charlist: :literal,
    word_list: :literal,
    atom: :literal,
    convention: :literal,
    list: :literal,
    map: :literal,
    tuple: :literal,
    bitstring: :literal,
    bitstring_spec: :literal,
    regex: :literal,
    datetime: :literal,
    alias: :literal,
    collection: :call,
    collection_arity: :call,
    string_call: :call,
    string_byte: :call,
    map_keyword: :call,
    keyword_delete: :call,
    map_set: :call,
    period_boundary: :call,
    temporal_order: :call,
    call_removal: :call,
    default_drop: :call,
    mode_swap: :call,
    numeric: :call,
    math: :call,
    integer_call: :call,
    return_value: :function,
    pattern_swap: :pattern,
    pattern_wildcard: :pattern,
    rescue_type: :clause,
    guard_drop: :clause,
    clause_drop: :clause,
    genserver: :otp
  ]

  @categories [:operator, :literal, :call, :condition, :function, :pattern, :clause, :otp]

  @doc "Every family name, in registry order."
  @spec families() :: [atom()]
  def families, do: Keyword.keys(@families)

  @doc "The operator categories."
  @spec categories() :: [atom()]
  def categories, do: @categories

  @doc "The category of a family, or `nil` for an unknown name."
  @spec category(atom()) :: atom() | nil
  def category(family), do: Keyword.get(@families, family)

  @doc """
  Expands an `operators:` setting to family names in registry order: `:default` and
  `:all` are every family; a list holds families and categories.
  """
  @spec expand(:default | :all | [atom()]) :: [atom()]
  def expand(setting) when setting in [:default, :all], do: families()

  def expand(names) when is_list(names) do
    for {family, category} <- @families,
        family in names or category in names,
        do: family
  end
end
