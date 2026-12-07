defmodule Juggernaut.Config.Loader do
  @moduledoc """
  Reads and checks `.juggernaut.exs` (see the [configuration guide](configuration.md)).

  Checked in this order, each failure a config error naming the file:

    1. the file evaluates (syntax errors, raises, throws and exits are reported, never
       crash the task);
    2. the result is a keyword list;
    3. no key is given twice, at the top level or inside a nested group (checked before
       NimbleOptions, whose message for that case is `unknown options`);
    4. NimbleOptions validation: unknown keys reported together, nested errors with their
       path.
  """

  alias Juggernaut.Config.Schema
  alias Juggernaut.Error

  # Dialyzer on Elixir 1.20 and OTP 29 reports a MapSet built here and passed on to MapSet
  # functions as a mismatch with its opaque type. The MapSets are used only through the MapSet
  # API, so these are false positives; only these functions are excused.
  @dialyzer {:no_opaque, first_duplicate: 2}

  @file_name ".juggernaut.exs"

  @nested [
    [:thresholds],
    [:timeout],
    [:connections],
    [:test_lanes],
    [:test_lanes, :integration],
    [:test_lanes, :integration, :timeout]
  ]

  @doc "The config file name, relative to the project root."
  @spec file_name() :: String.t()
  def file_name, do: @file_name

  @doc """
  Reads the config of the project at `root`: `{:ok, options, path, given}` with defaults
  filled (`path` is `nil` when there is no file; `given` lists the top-level keys the file
  sets, so a default can be told from the same value written out), or a config error.
  """
  @spec load(Path.t()) :: {:ok, keyword(), Path.t() | nil, [atom()]} | {:error, Error.t()}
  def load(root) do
    path = Path.join(root, @file_name)

    with {:ok, raw} <- read(path),
         {:ok, opts} <- check(raw) do
      {:ok, opts, if(File.regular?(path), do: path), Keyword.keys(raw)}
    end
  end

  @doc "Evaluates `path`; a missing file is an empty keyword list."
  @spec read(Path.t()) :: {:ok, term()} | {:error, Error.t()}
  def read(path) do
    if File.regular?(path), do: evaluate(path), else: {:ok, []}
  end

  defp evaluate(path) do
    {term, _binding} = Code.eval_file(path)
    {:ok, term}
  rescue
    exception -> {:error, error("could not evaluate: " <> Exception.message(exception))}
  catch
    kind, value -> {:error, error("could not evaluate: #{kind} #{inspect(value)}")}
  end

  @doc "Checks an evaluated config term and validates it against the schema."
  @spec check(term()) :: {:ok, keyword()} | {:error, Error.t()}
  def check(term) do
    with :ok <- keyword(term),
         :ok <- no_duplicates(term, []),
         :ok <- nested_no_duplicates(term) do
      validate(term)
    end
  end

  defp keyword(term) do
    if is_list(term) and Keyword.keyword?(term),
      do: :ok,
      else: {:error, error("must evaluate to a keyword list, got: #{inspect(term)}")}
  end

  defp nested_no_duplicates(opts) do
    Enum.find_value(@nested, :ok, fn path -> nested_check(dig(opts, path), path) end)
  end

  # The value at `path` through nested keyword lists, or nil where one is not.
  defp dig(value, []), do: value

  defp dig(opts, [key | rest]) do
    if is_list(opts) and Keyword.keyword?(opts), do: dig(Keyword.get(opts, key), rest)
  end

  defp nested_check([_ | _] = value, path) do
    with true <- Keyword.keyword?(value),
         {:error, _} = error <- no_duplicates(value, path) do
      error
    else
      _ -> nil
    end
  end

  defp nested_check(_value, _path), do: nil

  defp no_duplicates(opts, path) do
    case opts |> Keyword.keys() |> first_duplicate(MapSet.new()) do
      nil -> :ok
      key -> {:error, error("key #{inspect(key)} given twice" <> in_path(path))}
    end
  end

  defp first_duplicate([], _seen), do: nil

  defp first_duplicate([key | rest], seen) do
    if MapSet.member?(seen, key), do: key, else: first_duplicate(rest, MapSet.put(seen, key))
  end

  defp in_path([]), do: ""
  defp in_path(path), do: " (in options #{inspect(path)})"

  defp validate(opts) do
    case Schema.validate(opts) do
      {:ok, validated} -> {:ok, Enum.map(validated, &ordered/1)}
      {:error, %NimbleOptions.ValidationError{} = e} -> {:error, error(Exception.message(e))}
    end
  end

  # NimbleOptions returns nested groups in no fixed order; give them the schema's order.
  defp ordered({:thresholds, value}), do: {:thresholds, in_order(value, [:core, :changed, :per])}
  defp ordered({:timeout, value}), do: {:timeout, in_order(value, [:multiplier, :min_ms])}

  defp ordered({:connections, value}),
    do: {:connections, in_order(value, [:budget, :per_worker])}

  defp ordered({:test_lanes, value}) do
    integration = Keyword.fetch!(value, :integration)
    timeout = Keyword.fetch!(integration, :timeout)

    {:test_lanes,
     [
       integration: [
         tags: Keyword.fetch!(integration, :tags),
         paths: Keyword.fetch!(integration, :paths),
         timeout:
           for(
             key <- [:multiplier, :min_ms],
             Keyword.has_key?(timeout, key),
             do: {key, timeout[key]}
           )
       ]
     ]}
  end

  defp ordered(pair), do: pair

  defp in_order(value, keys), do: for(key <- keys, do: {key, Keyword.fetch!(value, key)})

  @doc "A config error whose message names the config file."
  @spec error(String.t(), map()) :: Error.t()
  def error(message, details \\ %{}) do
    Error.config("#{@file_name}: #{message}", Map.put(details, :file, @file_name))
  end
end
