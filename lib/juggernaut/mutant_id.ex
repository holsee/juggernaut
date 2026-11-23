defmodule Juggernaut.MutantId do
  @moduledoc """
  Canonical mutant keys and short ids (`DESIGN.md` §6).

  The key names a mutant by where it is inside its function clause and what it changes,
  never by line number, so an edit outside the clause keeps it:

      <Module>|<fun>/<arity>|c<clause>|p<path>|<operator>:<variant>|r<rhash>
      Elixir.Notbot.Approvals.Grant|check/2|c1|p2.0.1|relational:>=|r3fa9c1d2e4b5

  The short id shown everywhere is `<Alias>.<fun>/<arity>:<operator>:<h7>`, where `h7` is
  the first 7 hex digits of the key's SHA-256. When two mutants of a run share those
  digits, each of them gets one more digit until they differ.
  """

  @short 7

  @type parts :: %{
          module: module(),
          function: {atom(), arity()},
          clause: non_neg_integer(),
          path: [non_neg_integer()],
          operator: atom(),
          variant: String.t() | nil,
          replacement: String.t()
        }

  @doc "The canonical key of a mutant."
  @spec key(parts()) :: String.t()
  def key(%{module: module, function: {fun, arity}} = parts) do
    Enum.join(
      [
        Atom.to_string(module),
        "#{fun}/#{arity}",
        "c#{parts.clause}",
        "p" <> Enum.map_join(parts.path, ".", &Integer.to_string/1),
        "#{parts.operator}:#{parts.variant || "-"}",
        "r" <> rhash(parts.replacement)
      ],
      "|"
    )
  end

  @doc "The first 12 hex digits of the SHA-256 of a rendered replacement."
  @spec rhash(String.t()) :: String.t()
  def rhash(replacement), do: replacement |> sha() |> binary_part(0, 12)

  @doc """
  Short ids for `entries` (`{key, module, function, operator}`), as a map from key to id.
  Deterministic: the same set of keys always gets the same ids. `digits` (default 7) is
  the shortest hash part.
  """
  @spec short_ids([{String.t(), module(), {atom(), arity()}, atom()}], pos_integer()) ::
          %{String.t() => String.t()}
  def short_ids(entries, digits \\ @short) do
    hashes = entries |> Enum.map(fn {key, _m, _f, _o} -> {key, sha(key)} end) |> Map.new()
    widths = widen(Map.to_list(hashes), digits, %{})

    Map.new(entries, fn {key, module, {fun, arity}, operator} ->
      hash = binary_part(Map.fetch!(hashes, key), 0, Map.fetch!(widths, key))
      {key, "#{alias_name(module)}.#{fun}/#{arity}:#{operator}:#{hash}"}
    end)
  end

  defp widen([], _n, acc), do: acc

  defp widen(entries, n, acc) do
    entries
    |> Enum.group_by(fn {_key, hash} -> binary_part(hash, 0, n) end)
    |> Enum.reduce(acc, fn
      {_prefix, [{key, _hash}]}, acc -> Map.put(acc, key, n)
      {_prefix, group}, acc when n < 64 -> widen(group, n + 1, acc)
      {_prefix, group}, acc -> Enum.reduce(group, acc, fn {key, _h}, a -> Map.put(a, key, n) end)
    end)
  end

  @doc "The hash part of a short id (after the last `:`)."
  @spec hash_part(String.t()) :: String.t()
  def hash_part(id), do: id |> String.split(":") |> List.last()

  @doc """
  Finds the one mutant `query` names among `mutants` (anything with `:id` and `:key`): a
  full short id, a canonical key, its hash part, or a unique hex prefix of the hash part of
  4 or more digits.
  """
  @spec find([%{id: String.t(), key: String.t()}], String.t()) ::
          {:ok, map()} | {:error, :unknown} | {:error, {:ambiguous, [String.t()]}}
  def find(mutants, query) do
    exact =
      Enum.filter(mutants, &(&1.id == query or &1.key == query or hash_part(&1.id) == query))

    case exact do
      [mutant] -> {:ok, mutant}
      [] -> by_prefix(mutants, query)
      many -> {:error, {:ambiguous, Enum.map(many, & &1.id)}}
    end
  end

  defp by_prefix(mutants, query) do
    if String.length(query) >= 4 and String.match?(query, ~r/\A[0-9a-f]+\z/) do
      mutants
      |> Enum.filter(&String.starts_with?(hash_part(&1.id), query))
      |> one()
    else
      {:error, :unknown}
    end
  end

  defp one([mutant]), do: {:ok, mutant}
  defp one([]), do: {:error, :unknown}
  defp one(many), do: {:error, {:ambiguous, Enum.map(many, & &1.id)}}

  defp alias_name(module), do: module |> Module.split() |> List.last()

  defp sha(text), do: :sha256 |> :crypto.hash(text) |> Base.encode16(case: :lower)
end
