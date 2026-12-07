defmodule Juggernaut.Config.Mutare do
  @moduledoc """
  Converts a Mutare 0.5.1 `.mutare.exs` to Juggernaut configuration (design notes §3,
  `mix juggernaut.install --from-mutare`).

  Only `call_routes` carries over. A route is `{Mod, :fun, treatment}` or
  `{Mod, :fun, arity, treatment}`:

    * `:raw` with an arity becomes a `raw_calls` entry listing every position, from 0 (the
      value piped in) to `arity - 1`, so nothing in the call is mutated, as in Mutare;
    * `:raw` without an arity becomes a whole `raw_calls` entry, with a note: Mutare keeps
      the value piped into the call (and the pipe upstream of it) as written, where a
      whole entry keeps only the arguments in the brackets and mutates the piped value
      (design notes §8.2). Listing the call per arity with its positions keeps it;
    * `:skip` becomes a `skip_calls` entry;
    * a list of per-argument treatments becomes a `raw_calls` entry with the positions
      marked `:raw`, when every other position is `:expression` (mutated as usual);
    * anything else is a warning naming the route, and is not converted.

  Other `.mutare.exs` keys are listed in a warning: they have no Juggernaut equivalent
  or are covered by defaults (`mutare:ignore` comments keep working, with a warning that
  1.0 drops `mutare:ignore` from the default `ignore_prefixes`, HOL-217).
  """

  @type conversion :: %{raw_calls: [tuple()], skip_calls: [tuple()], warnings: [String.t()]}

  @doc "Evaluates the contents of a `.mutare.exs` file."
  @spec parse(String.t()) :: {:ok, term()} | {:error, String.t()}
  def parse(contents) do
    {term, _binding} = Code.eval_string(contents, [], file: ".mutare.exs")
    {:ok, term}
  rescue
    exception -> {:error, ".mutare.exs: could not evaluate: " <> Exception.message(exception)}
  end

  @doc "Converts an evaluated `.mutare.exs` keyword list."
  @spec convert(term()) :: conversion()
  def convert(config) do
    if Keyword.keyword?(config) do
      config
      |> Keyword.get(:call_routes)
      |> List.wrap()
      |> Enum.reduce(%{raw_calls: [], skip_calls: [], warnings: [], notes: []}, &route/2)
      |> Map.new(fn {key, list} -> {key, Enum.reverse(list)} end)
      |> add_unconverted_keys(config)
    else
      not_keyword(config)
    end
  end

  defp not_keyword(config) do
    %{
      raw_calls: [],
      skip_calls: [],
      warnings: [".mutare.exs is not a keyword list, nothing converted: #{inspect(config)}"],
      notes: []
    }
  end

  defp route({mod, fun, treatment} = route, acc) when is_atom(mod) and is_atom(fun),
    do: treat(route, {mod, fun}, treatment, acc)

  defp route({mod, fun, arity, treatment} = route, acc)
       when is_atom(mod) and is_atom(fun) and is_integer(arity),
       do: treat(route, {mod, fun, arity}, treatment, acc)

  defp route(other, acc),
    do: warn(acc, "call route #{inspect(other)} is not a route; not converted")

  defp treat(route, {mod, fun} = call, :raw, acc) do
    acc
    |> push(:raw_calls, call)
    |> push(
      :notes,
      "call route #{inspect(route)} became #{inspect(call)}, which mutates the value piped " <>
        "into the call, where Mutare kept it as written; to keep it, list the call per " <>
        "arity with its positions from 0: {#{inspect(mod)}, #{inspect(fun)}, arity, " <>
        "[0, ..., arity - 1]}"
    )
  end

  defp treat(_route, {_mod, _fun, 0} = call, :raw, acc), do: push(acc, :raw_calls, call)

  defp treat(_route, {mod, fun, arity}, :raw, acc),
    do: push(acc, :raw_calls, {mod, fun, arity, Enum.to_list(0..(arity - 1))})

  defp treat(_route, call, :skip, acc), do: push(acc, :skip_calls, call)

  defp treat(route, call, treatments, acc) when is_list(treatments) do
    positions = for {:raw, index} <- Enum.with_index(treatments), do: index
    others = Enum.reject(treatments, &(&1 in [:raw, :expression]))

    cond do
      others != [] -> unsupported(acc, route, others)
      positions == [] -> acc
      true -> push(acc, :raw_calls, with_positions(call, length(treatments), positions))
    end
  end

  defp treat(route, _call, treatment, acc), do: unsupported(acc, route, [treatment])

  defp with_positions({mod, fun}, arity, positions), do: {mod, fun, arity, positions}
  defp with_positions({mod, fun, arity}, _length, positions), do: {mod, fun, arity, positions}

  defp unsupported(acc, route, treatments) do
    warn(
      acc,
      "call route #{inspect(route)} uses #{Enum.map_join(Enum.uniq(treatments), ", ", &inspect/1)}, " <>
        "which Juggernaut does not support; not converted"
    )
  end

  defp push(acc, key, value), do: Map.update!(acc, key, &[value | &1])
  defp warn(acc, message), do: push(acc, :warnings, message)

  defp add_unconverted_keys(result, config) do
    case config |> Keyword.keys() |> Enum.uniq() |> List.delete(:call_routes) do
      [] ->
        result

      keys ->
        message = ".mutare.exs keys not converted (no Juggernaut equivalent): #{inspect(keys)}"
        %{result | warnings: result.warnings ++ [message]}
    end
  end
end
