defmodule Juggernaut.Mutator.EctoGrammar do
  @moduledoc """
  The grammar of `Ecto.Query`'s macros, which the walk never offers as mutation sites
  (HOL-181): a mutant there does not compile, so it was only ever a compile error or,
  when poison isolation ran out of compiles finding it, an unproven mutant. Like Google's
  arid nodes and cargo-mutants' unmutated macro calls, the grammar is left as written and
  only the Elixir and query expressions inside it are walked.

  The grammar is: a binding (`o in "orders"`: only the source after `in` is walked), the
  binding list of a macro (`[o]` in `where(q, [o], ...)`), a join's qualifier (`:inner`),
  the clause keys of `from/2` (`join:`, `where:`, `select:`, ...), the keys of a join's
  options (`on:`, `as:`), of an ordering (`asc:`, `desc:`) and of an update or window
  (`set: [field: ...]`), and the binding list of `dynamic/2`. Values under those keys
  are walked. Inside a query, the literal grammar of `Ecto.Query.API` is left as
  written too: a fragment's SQL (`fragment("lower(?)", o.name)`) and the interval unit of
  `ago/2`, `from_now/2`, `datetime_add/3` and `date_add/3` (`"day"`), which Ecto checks
  when it compiles the query (review D-4). Their other arguments are walked. A call matches as a `raw_calls` entry `{Ecto.Query, fun}` would
  (`Juggernaut.Routing.matches?/3`), so a module's own `where/3` is ordinary code.
  """

  alias Juggernaut.Mutator.Calls
  alias Juggernaut.Mutator.Context
  alias Juggernaut.Routing

  @typedoc """
  How an argument is walked: `:expr` as any expression, `:skip` not at all, `:binding`
  only the source of an `in`, `:options` a keyword list whose keys are grammar,
  `:update` a keyword list of such keyword lists, `:clauses` the clauses of `from/2`.
  """
  @type shape :: :expr | :skip | :binding | :options | :update | :clauses

  @joins ~w(join inner_join left_join right_join cross_join full_join inner_lateral_join
            left_lateral_join cross_lateral_join array_join left_array_join)a

  # The macros whose expression follows a binding list: `fun(query, binding, expr)`, or
  # `fun(query, expr)`, with the shape of the expression.
  @clauses %{
    where: :expr,
    or_where: :expr,
    having: :expr,
    or_having: :expr,
    select: :expr,
    select_merge: :expr,
    group_by: :expr,
    preload: :expr,
    limit: :expr,
    offset: :expr,
    lock: :expr,
    order_by: :options,
    distinct: :options,
    update: :update,
    windows: :update
  }

  # The grammar positions of each macro by `{fun, arity}`: the fixed ones, then those of the
  # @clauses macros, with a binding list (arity 3) or without one (arity 2).
  @positions Map.merge(
               %{
                 {:from, 1} => %{0 => :binding},
                 {:from, 2} => %{0 => :binding, 1 => :clauses},
                 {:join, 3} => %{1 => :skip, 2 => :binding},
                 {:join, 4} => %{1 => :skip, 2 => :skip, 3 => :binding},
                 {:join, 5} => %{1 => :skip, 2 => :skip, 3 => :binding, 4 => :options},
                 {:dynamic, 2} => %{0 => :skip}
               },
               for(
                 {fun, shape} <- @clauses,
                 {arity, positions} <- [{3, %{1 => :skip, 2 => shape}}, {2, %{1 => shape}}],
                 into: %{},
                 do: {{fun, arity}, positions}
               )
             )

  # The `Ecto.Query.API` functions with a literal argument Ecto checks at compile time, by
  # `{fun, arity, position}`; a fragment's SQL is its first argument at any arity.
  @api [{:ago, 2, 1}, {:from_now, 2, 1}, {:datetime_add, 3, 2}, {:date_add, 3, 2}]

  @doc """
  Whether argument `position` (0-based, piped value included) of `call` holds a query,
  where `Ecto.Query.API` is written as local calls (`Context` `ecto_query?`): any argument
  of an `Ecto.Query` call but the queryable at position 0, which is Elixir, save for
  `from/1,2` (a binding) and `dynamic/1` (an expression) (review-0.6.0-d R2).
  """
  @spec query?(Calls.call() | atom() | nil, non_neg_integer(), Context.t()) :: boolean()
  def query?(%{fun: fun} = call, position, %Context{} = ctx),
    do:
      (position > 0 or fun in [:from, :dynamic]) and
        Routing.matches?({Ecto.Query, fun}, call, ctx)

  def query?(_call, _position, _ctx), do: false

  @doc "The shape of argument `position` (0-based, piped value included) of `call`."
  @spec shape(Calls.call() | atom() | nil, non_neg_integer(), Context.t()) :: shape()
  def shape(%{form: :local, fun: :fragment}, 0, %Context{ecto_query?: true}), do: :skip

  def shape(%{form: :local, fun: fun, arity: arity}, position, %Context{ecto_query?: true})
      when {fun, arity, position} in @api,
      do: :skip

  def shape(%{fun: fun, arity: arity} = call, position, %Context{} = ctx) do
    if Routing.matches?({Ecto.Query, fun}, call, ctx),
      do: @positions |> Map.get({fun, arity}, %{}) |> Map.get(position, :expr),
      else: :expr
  end

  def shape(_call, _position, _ctx), do: :expr

  @doc """
  The shape of the value under `key` in a keyword list of `shape`: a `from/2` clause by
  its name, an update's or a window's keyword list, else an expression.
  """
  @spec value(shape(), atom() | nil) :: shape()
  def value(:clauses, key) when key in @joins, do: :binding
  def value(:clauses, key) when key in [:order_by, :distinct], do: :options
  def value(:clauses, key) when key in [:update, :windows], do: :update
  def value(:update, _key), do: :options
  def value(_shape, _key), do: :expr
end
