defmodule Juggernaut.Mutant do
  @moduledoc """
  One replacement at one site (design notes §6, §14.1).

  `key` is the canonical key (the cache and triage key); `id` is the short id shown
  everywhere. `switch` is run-local: the integer that turns this mutant on in its
  compiled metamutant, `nil` until schemata are built. `location` positions are
  `{line, column}`, 1-based, in the original source. `diff` is a unified diff of the
  original file text.
  """

  @enforce_keys [:id, :key]
  defstruct [
    :id,
    :key,
    :switch,
    :file,
    :module,
    :function,
    :clause,
    :operator,
    :variant,
    :category,
    :location,
    :ignore,
    path: [],
    position: :runtime,
    original: "",
    replacement: "",
    diff: "",
    core?: false
  ]

  @type position :: :runtime | :pattern | :guard
  @type location :: %{
          start: {pos_integer(), pos_integer()},
          end: {pos_integer(), pos_integer()}
        }
  @type ignore :: %{
          prefix: String.t(),
          scope: :line | :region | :file,
          filter: [String.t()],
          reason: String.t(),
          line: pos_integer()
        }

  @type t :: %__MODULE__{
          id: String.t(),
          key: String.t(),
          switch: pos_integer() | nil,
          file: String.t(),
          module: module(),
          function: {atom(), arity()},
          clause: non_neg_integer(),
          path: [non_neg_integer()],
          operator: atom(),
          variant: String.t() | nil,
          category: atom(),
          position: position(),
          location: location(),
          original: String.t(),
          replacement: String.t(),
          diff: String.t(),
          core?: boolean(),
          ignore: ignore() | nil
        }

  @doc "The positions a site can be in."
  @spec positions() :: [position()]
  def positions, do: [:runtime, :pattern, :guard]

  @doc "`Module.fun/arity` of the function the mutant is in, without the `Elixir.` prefix."
  @spec mfa(t()) :: String.t()
  def mfa(%__MODULE__{module: module, function: {fun, arity}}),
    do: "#{inspect(module)}.#{fun}/#{arity}"

  @doc "The line the mutant starts on."
  @spec line(t()) :: pos_integer()
  def line(%__MODULE__{location: %{start: {line, _column}}}), do: line
end
