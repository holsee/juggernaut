defmodule Juggernaut.Routing do
  @moduledoc """
  Raw, skipped and arid calls (`DESIGN.md` §8.2, §8.4).

    * `raw_calls` - the call is still a site, but the listed argument positions (all
      when none are listed) are never walked: Mutare's `:raw`, used for compile-time
      DSL macros such as `Ecto.Query.from/2`;
    * `skip_calls` - the call, its arguments and the value piped into it are never
      walked: Mutare's `:skip`;
    * arid calls, in the inner lane only and never in core files: `Logger`, `IO` and
      `:telemetry` calls are skipped, the message argument of `raise/1,2` is raw, and
      `arid_calls` are skipped.

  An entry is `{Mod, :fun}`, `{Mod, :fun, arity}` or `{Mod, :fun, arity, [positions]}`;
  `Mod` (or `:fun`) may be `:*`. A local call matches a module's entry when the module
  is imported or `use`d by the enclosing module and the call is not to a function the
  module defines itself; only `:*` entries match a call to the module's own function.
  Skip entries are checked before raw ones.
  """

  alias Juggernaut.Mutator.Calls
  alias Juggernaut.Mutator.Context

  @arid [{Logger, :*}, {IO, :*}, {:telemetry, :*}]

  defstruct raw: [], skip: []

  @type entry ::
          {module() | :*, atom()}
          | {module() | :*, atom(), arity()}
          | {module() | :*, atom(), arity(), [non_neg_integer()]}
  @type decision :: :walk | :skip | {:raw, :all | [non_neg_integer()]}
  @type t :: %__MODULE__{raw: [entry()], skip: [entry()]}

  @doc """
  The routing of a run: `raw_calls`, `skip_calls` and `arid_calls` from `opts`; arid
  calls apply when `arid?` is true (inner lane, non-core file).
  """
  @spec new(keyword(), boolean()) :: t()
  def new(opts, arid?) do
    skip = Keyword.get(opts, :skip_calls, [])
    raw = Keyword.get(opts, :raw_calls, [])

    if arid? do
      %__MODULE__{
        skip: skip ++ @arid ++ Keyword.get(opts, :arid_calls, []),
        raw: raw ++ [{Kernel, :raise, 1, [0]}, {Kernel, :raise, 2, [1]}]
      }
    else
      %__MODULE__{skip: skip, raw: raw}
    end
  end

  @doc "The routing decision for a resolved call, and the entry that decided it."
  @spec route(t(), Calls.call(), Context.t()) :: {decision(), entry() | nil}
  def route(%__MODULE__{} = routing, call, ctx) do
    case Enum.find(routing.skip, &matches?(&1, call, ctx)) do
      nil -> raw(routing, call, ctx)
      entry -> {:skip, entry}
    end
  end

  defp raw(routing, call, ctx) do
    case Enum.find(routing.raw, &matches?(&1, call, ctx)) do
      nil -> {:walk, nil}
      {_m, _f, _a, positions} = entry -> {{:raw, positions}, entry}
      entry -> {{:raw, :all}, entry}
    end
  end

  @doc "Whether `entry` matches `call` at `ctx`."
  @spec matches?(entry(), Calls.call(), Context.t()) :: boolean()
  def matches?(entry, call, ctx) do
    {module, fun, arity} = parts(entry)

    module_match?(module, call, ctx) and fun in [:*, call.fun] and arity in [nil, call.arity]
  end

  defp parts({module, fun}), do: {module, fun, nil}
  defp parts({module, fun, arity}), do: {module, fun, arity}
  defp parts({module, fun, arity, _positions}), do: {module, fun, arity}

  defp module_match?(:*, _call, _ctx), do: true

  defp module_match?(module, %{module: called} = call, ctx) do
    cond do
      own_local?(call, ctx) -> false
      called == module -> true
      true -> called == nil and call.form != :remote and module in ctx.imports
    end
  end

  defp own_local?(%{module: called, form: form}, %Context{module: current}),
    do: form != :remote and called == current and current != nil
end
