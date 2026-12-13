defmodule Juggernaut.MutatorHelpers do
  @moduledoc """
  Runs the mutator over source text in tests: `mutate/2` returns the whole result,
  `changes/3` the `{original, replacement, variant}` of one family's mutants in a module
  wrapped around `code`, and `compile_failures/2` the mutants that do not compile.
  """

  alias Juggernaut.Diff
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

  @doc """
  The mutants of `source` (as `lib/t.ex`) whose file, with the mutant in place, does not
  compile, each with the compiler's errors (HOL-382). The modules each compile defines
  are purged again.
  """
  @spec compile_failures(String.t(), keyword()) :: [{Juggernaut.Mutant.t(), [String.t()]}]
  def compile_failures(source, opts \\ []) do
    lines = String.split(source, "\n")
    previous = Code.get_compiler_option(:ignore_module_conflict)
    Code.put_compiler_option(:ignore_module_conflict, true)

    try do
      for mutant <- mutate(source, opts).mutants,
          text = lines |> Diff.patch(mutant.location, mutant.replacement) |> Enum.join("\n"),
          {:error, errors} <- [compile(text)],
          do: {mutant, errors}
    after
      Code.put_compiler_option(:ignore_module_conflict, previous)
    end
  end

  @doc "Compiles `text`, a file of modules, and purges them: `:ok`, or the compiler's errors."
  @spec compile(String.t()) :: :ok | {:error, [String.t()]}
  def compile(text) do
    {result, diagnostics} =
      Code.with_diagnostics(fn ->
        try do
          for {module, _binary} <- Code.compile_string(text, "lib/t.ex") do
            :code.purge(module)
            :code.delete(module)
          end

          :ok
        rescue
          _error -> :error
        end
      end)

    if result == :ok,
      do: :ok,
      else: {:error, for(%{severity: :error, message: message} <- diagnostics, do: message)}
  end
end
