defmodule Juggernaut.Mutator.Calls do
  @moduledoc """
  Resolves a call site to `{module, function, arguments}` and rebuilds it in the form it
  was written.

  Three forms are recognised: a remote call (`Enum.sort(xs)`, `:math.pi()`, an aliased
  module), a local call (`min(a, b)`, resolved to the module's own function, then
  `Kernel`, then a module it imports) and a pipe (`xs |> Enum.sort()`, resolved as the
  call it is sugar for, with the piped value as the first argument). The call on the
  right of a pipe is not resolved on its own: the `|>` node stands for it, so a family
  never sees a call one argument short.
  """

  alias Juggernaut.Mutator.AST
  alias Juggernaut.Mutator.Context

  @kernel MapSet.new(Kernel.__info__(:functions) ++ Kernel.__info__(:macros))

  @type call :: %{
          module: module() | nil,
          fun: atom(),
          args: [Macro.t()],
          arity: arity(),
          form: :remote | :local | :pipe,
          node: Macro.t()
        }

  @doc "Resolves `node` to a call, or `:error` when it is not one."
  @spec resolve(Macro.t(), Context.t()) :: {:ok, call()} | :error
  def resolve(_node, %Context{pipe_stage?: true}), do: :error
  def resolve({:|>, _meta, [_left, _right]} = node, ctx), do: pipe(node, ctx)

  def resolve({{:., _dot, [target, fun]}, _meta, args} = node, ctx)
      when is_atom(fun) and is_list(args),
      do: remote(node, target, fun, ctx)

  def resolve({fun, _meta, args} = node, ctx) when is_atom(fun) and is_list(args),
    do: local(node, ctx)

  def resolve(_node, _ctx), do: :error

  defp pipe({:|>, _meta, [left, right]} = node, ctx) do
    case resolve(right, ctx) do
      {:ok, %{form: :remote} = call} ->
        {:ok, piped(call, call.module, left, node)}

      {:ok, %{form: :local} = call} ->
        {:ok, piped(call, local_module(call.fun, call.arity + 1, ctx), left, node)}

      _other ->
        :error
    end
  end

  defp piped(call, module, left, node),
    do: %{
      call
      | module: module,
        args: [left | call.args],
        arity: call.arity + 1,
        form: :pipe,
        node: node
    }

  defp remote({_head, _meta, args} = node, target, fun, ctx) do
    case target_module(target, ctx) do
      {:ok, module} -> {:ok, call(module, fun, args, :remote, node)}
      :error -> :error
    end
  end

  defp local({fun, _meta, args} = node, ctx) do
    if special?(fun),
      do: :error,
      else: {:ok, call(local_module(fun, length(args), ctx), fun, args, :local, node)}
  end

  defp call(module, fun, args, form, node),
    do: %{module: module, fun: fun, args: args, arity: length(args), form: form, node: node}

  @doc """
  The call rebuilt with another function name and arguments, in its written form: a
  pipe stays a pipe (its first argument is the piped value).
  """
  @spec rebuild(call(), atom(), [Macro.t()]) :: Macro.t()
  def rebuild(%{form: :pipe, node: {:|>, meta, [_left, right]}}, fun, [first | rest]) do
    {:|>, meta, [first, rebuild_call(right, fun, rest)]}
  end

  def rebuild(%{node: node}, fun, args), do: rebuild_call(node, fun, args)

  defp rebuild_call({{:., dot_meta, [target, _old]}, meta, _args}, fun, args),
    do: {{:., dot_meta, [target, fun]}, meta, args}

  defp rebuild_call({_old, meta, _args}, fun, args), do: {fun, meta, args}

  # Timeout and duration argument positions (0-based), from Mutare 0.5.1
  # `lib/mutare/mutators/integer_literal.ex` (MIT, see NOTICE). A literal there is a
  # duration, not a value the code computes with, so `integer` leaves it alone.
  @timeouts %{
    {Process, :sleep, 1} => [0],
    {:timer, :sleep, 1} => [0],
    {Process, :send_after, 3} => [2],
    {Process, :send_after, 4} => [2],
    {GenServer, :call, 3} => [2],
    {GenServer, :multi_call, 4} => [3],
    {GenServer, :stop, 3} => [2],
    {Agent, :get, 3} => [2],
    {Agent, :get, 5} => [4],
    {Agent, :get_and_update, 3} => [2],
    {Agent, :get_and_update, 5} => [4],
    {Agent, :update, 3} => [2],
    {Agent, :update, 5} => [4],
    {Agent, :stop, 3} => [2],
    {Supervisor, :stop, 3} => [2],
    {DynamicSupervisor, :stop, 3} => [2],
    {Task, :await, 2} => [1],
    {Task, :await_many, 2} => [1],
    {Task, :yield, 2} => [1],
    {Task, :yield_many, 2} => [1],
    {Task, :shutdown, 2} => [1],
    {:timer, :seconds, 1} => [0],
    {:timer, :minutes, 1} => [0],
    {:timer, :hours, 1} => [0],
    {:timer, :hms, 3} => [0, 1, 2],
    {:timer, :apply_after, 2} => [0],
    {:timer, :apply_after, 4} => [0],
    {:timer, :apply_interval, 2} => [0],
    {:timer, :apply_interval, 4} => [0],
    {:timer, :send_after, 2} => [0],
    {:timer, :send_after, 3} => [0],
    {:timer, :send_interval, 2} => [0],
    {:timer, :send_interval, 3} => [0],
    {:timer, :exit_after, 2} => [0],
    {:timer, :exit_after, 3} => [0],
    {:timer, :kill_after, 1} => [0],
    {:timer, :kill_after, 2} => [0]
  }

  @doc "Whether argument `index` (0-based, piped value included) of `call` is a timeout."
  @spec timeout_arg?(call(), non_neg_integer()) :: boolean()
  def timeout_arg?(%{module: module, fun: fun, arity: arity}, index) do
    index in Map.get(@timeouts, {module, fun, arity}, [])
  end

  @doc "Whether `fun/arity` is a function or macro of `Kernel`."
  @spec kernel?(atom(), arity()) :: boolean()
  def kernel?(fun, arity), do: MapSet.member?(@kernel, {fun, arity})

  @doc "The module of a remote call's target: an alias, `__MODULE__` or an Erlang atom."
  @spec target_module(Macro.t(), Context.t()) :: {:ok, module()} | :error
  def target_module(target, ctx) do
    case AST.literal_value(target) do
      {:ok, module} when is_atom(module) -> {:ok, module}
      _other -> AST.alias_module(target, ctx.aliases, ctx.module)
    end
  end

  defp local_module(fun, arity, ctx) do
    cond do
      MapSet.member?(ctx.locals, {fun, arity}) -> ctx.module
      kernel?(fun, arity) -> Kernel
      true -> Enum.find(ctx.imports, &exports?(&1, fun, arity))
    end
  end

  defp exports?(module, fun, arity) do
    Code.ensure_loaded?(module) and
      (function_exported?(module, fun, arity) or macro_exported?(module, fun, arity))
  end

  @special ~w(__block__ __aliases__ __MODULE__ __ENV__ __CALLER__ __DIR__ __STACKTRACE__ case
              cond receive try for with quote unquote unquote_splicing fn import alias require
              super % %{} {} <<>> :: ^ = & . -> when |> @)a

  defp special?(fun) do
    fun in @special or Macro.operator?(fun, 2) or Macro.operator?(fun, 1)
  end
end
