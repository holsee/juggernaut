defmodule Juggernaut.MutatorHelpers do
  @moduledoc """
  Runs the mutator over source text in tests: `mutate/2` returns the whole result,
  `changes/3` the `{original, replacement, variant}` of one family's mutants in a module
  wrapped around `code`.
  """

  alias Juggernaut.Mutator

  @doc "The mutator's result for `source` as `lib/t.ex`; `opts` override the defaults."
  @spec mutate(String.t(), keyword()) :: Mutator.result()
  def mutate(source, opts \\ []) do
    {:ok, result} =
      Mutator.mutate("lib/t.ex", source, Map.merge(Mutator.default_opts(), Map.new(opts)))

    result
  end

  @doc "The source of a module `T` holding `code`."
  @spec module(String.t()) :: String.t()
  def module(code), do: "defmodule T do\n" <> code <> "\nend\n"

  @doc "`{original, replacement, variant}` of `family`'s mutants of `code` inside module `T`."
  @spec changes(String.t(), atom(), keyword()) :: [{String.t(), String.t(), String.t() | nil}]
  def changes(code, family, opts \\ []) do
    result = code |> module() |> mutate(Keyword.put(opts, :families, [family]))
    Enum.map(result.mutants, &{&1.original, &1.replacement, &1.variant})
  end
end
