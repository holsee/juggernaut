defmodule Juggernaut.Routing do
  @moduledoc """
  Raw, skipped and arid calls (design notes §8.2, §8.4).

    * `raw_calls` - the call is still a site, but the listed argument positions are never
      walked, used for compile-time DSL macros such as `Ecto.Query.from/2`. With none
      listed, the arguments in the call's brackets are never walked, and the value piped
      into it (position 0) is: unlike Mutare's whole `:raw`, which keeps the piped value
      and the pipe upstream of it as written. Listing every position, 0 included, is
      Mutare's `:raw`;
    * `skip_calls` - the call, its arguments and the value piped into it are never
      walked: Mutare's `:skip`;
    * arid calls, in the inner lane only and never in core code: `Logger`, `IO` and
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
  @arid_raw [{Kernel, :raise, 1, [0]}, {Kernel, :raise, 2, [1]}]

  defstruct raw: [], skip: [], arid_skip: [], arid_raw: [], arid: false

  @type entry ::
          {module() | :*, atom()}
          | {module() | :*, atom(), arity()}
          | {module() | :*, atom(), arity(), [non_neg_integer()]}
  @type decision :: :walk | :skip | {:raw, :all | [non_neg_integer()]}
  @type arid :: boolean() | (module() | nil -> boolean())
  @type t :: %__MODULE__{
          raw: [entry()],
          skip: [entry()],
          arid_skip: [entry()],
          arid_raw: [entry()],
          arid: arid()
        }

  @doc """
  The routing of a run: `raw_calls`, `skip_calls` and `arid_calls` from `opts`. Arid
  calls apply where `arid` says: `true` or `false` for the whole file, or a function of
  the enclosing module (inner lane: true outside core, whether core is given as files
  or as modules).
  """
  @spec new(keyword(), arid()) :: t()
  def new(opts, arid) do
    %__MODULE__{
      skip: Keyword.get(opts, :skip_calls, []),
      raw: Keyword.get(opts, :raw_calls, []),
      arid_skip: @arid ++ Keyword.get(opts, :arid_calls, []),
      arid_raw: @arid_raw,
      arid: arid
    }
  end

  @doc "Whether arid calls apply anywhere under `routing`."
  @spec arid?(t()) :: boolean()
  def arid?(%__MODULE__{arid: arid}), do: arid != false

  @doc "`routing` with arid calls turned off: the gate lane's routing of the same file."
  @spec without_arid(t()) :: t()
  def without_arid(%__MODULE__{} = routing), do: %{routing | arid: false}

  @doc "The routing decision for a resolved call, and the entry that decided it."
  @spec route(t(), Calls.call(), Context.t()) :: {decision(), entry() | nil}
  def route(%__MODULE__{} = routing, call, ctx) do
    {skip, raw} =
      if arid_at?(routing.arid, ctx.module),
        do: {routing.skip ++ routing.arid_skip, routing.raw ++ routing.arid_raw},
        else: {routing.skip, routing.raw}

    case Enum.find(skip, &matches?(&1, call, ctx)) do
      nil -> raw(raw, call, ctx)
      entry -> {:skip, entry}
    end
  end

  defp arid_at?(arid, _module) when is_boolean(arid), do: arid
  defp arid_at?(arid, module) when is_function(arid, 1), do: arid.(module)

  defp raw(entries, call, ctx) do
    case Enum.find(entries, &matches?(&1, call, ctx)) do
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
