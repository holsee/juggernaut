defmodule Juggernaut.CLI.Options do
  @moduledoc """
  Argument parsing shared by every `mix juggernaut*` task (design notes §3).

  A task declares its flags once as a spec:

      [
        options: [
          lane: [type: {:enum, [:inner, :gate, :release]}, default: :gate, doc: "Preset."],
          files: [type: :string, keep: true, value: "PATH", doc: "Files to mutate."],
          format: [type: {:enum, [:human, :agent]}, default: :human, env: "JUGGERNAUT_FORMAT"]
        ],
        aliases: [f: :files],
        positional: {0, :infinity},
        exclusive: [[:files, :since, :full]]
      ]

  `parse/3` runs `OptionParser` in strict mode with switches derived from the spec, then
  validates and fills defaults with NimbleOptions. Every failure is a
  `Juggernaut.Error` of type `:usage` (exit 2). `--help`/`-h` is always accepted.

  Option types: `:boolean`, `:string`, `:pos_integer`, `:non_neg_integer`,
  `{:enum, atoms}`, `:duration` (`250ms`, `90s`, `5m`, `1h` or `0`; cast to milliseconds)
  and `:run_ref` (`latest`, `latest~N` or a run id; cast to `{:latest, n}` or `{:id, id}`).
  A boolean whose default is `true` is documented as `--no-<name>`.
  """

  alias Juggernaut.Error

  @type spec :: keyword()
  @type parsed :: {:ok, keyword(), [String.t()]} | :help | {:error, Error.t()}

  @run_id ~r/\A\d{8}T\d{6}Z-[0-9a-f]{4,}\z/
  @duration ~r/\A(\d+)(ms|s|m|h)\z/
  @unit_ms %{"ms" => 1, "s" => 1_000, "m" => 60_000, "h" => 3_600_000}

  @doc "Parses `argv` against `spec`; `env` supplies environment defaults."
  @spec parse([String.t()], spec(), %{String.t() => String.t()}) :: parsed()
  def parse(argv, spec, env \\ System.get_env()) do
    options = Keyword.fetch!(spec, :options)
    switches = [{:help, :boolean} | Enum.map(options, &switch/1)]
    aliases = [{:h, :help} | Keyword.get(spec, :aliases, [])]
    {parsed, args, invalid} = OptionParser.parse(argv, strict: switches, aliases: aliases)

    cond do
      invalid != [] -> {:error, invalid_error(hd(invalid), switches)}
      parsed[:help] -> :help
      true -> validate(parsed, args, spec, env)
    end
  end

  defp validate(parsed, args, spec, env) do
    options = Keyword.fetch!(spec, :options)

    with {:ok, given} <- collect(parsed, options, env),
         {:ok, opts} <- validate_options(given, options),
         :ok <- check_exclusive(opts, Keyword.get(spec, :exclusive, [])),
         :ok <- check_positional(args, Keyword.get(spec, :positional, {0, 0})) do
      {:ok, opts, args}
    end
  end

  defp switch({name, opts}) do
    base = switch_type(opts[:type])
    {name, if(opts[:keep], do: [base, :keep], else: base)}
  end

  defp switch_type(:boolean), do: :boolean
  defp switch_type(type) when type in [:pos_integer, :non_neg_integer], do: :integer
  defp switch_type(_type), do: :string

  defp invalid_error({flag, value}, switches) do
    known? = Enum.any?(switches, fn {name, _} -> flag_name(name) == flag end)

    cond do
      not known? -> Error.usage("unknown option #{flag}", %{option: flag})
      is_nil(value) -> Error.usage("missing value for #{flag}", %{option: flag})
      true -> Error.usage("invalid value for #{flag}: #{inspect(value)}", %{option: flag})
    end
  end

  # Repeatable flags become lists; absent flags take their environment default.
  defp collect(parsed, options, env) do
    Enum.reduce_while(options, {:ok, []}, fn {name, opts}, {:ok, acc} ->
      case given(parsed, name, opts, env) do
        :absent -> {:cont, {:ok, acc}}
        {:ok, value} -> {:cont, {:ok, [{name, value} | acc]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp given(parsed, name, opts, env) do
    cond do
      opts[:keep] && Keyword.has_key?(parsed, name) -> {:ok, Keyword.get_values(parsed, name)}
      Keyword.has_key?(parsed, name) -> {:ok, Keyword.fetch!(parsed, name)}
      true -> from_env(opts, env)
    end
  end

  defp from_env(opts, env) do
    var = opts[:env]
    value = if var, do: Map.get(env, var, ""), else: ""

    case value do
      "" -> :absent
      value -> env_cast(var, opts, value)
    end
  end

  # A value listed in `env_ignore` that this option does not accept is ignored.
  defp env_cast(var, opts, value) do
    case do_cast(opts[:type], value) do
      {:ok, _} = ok -> ok
      {:error, reason} -> env_error(var, value, reason, Keyword.get(opts, :env_ignore, []))
    end
  end

  defp env_error(var, value, reason, ignore) do
    if value in ignore,
      do: :absent,
      else: {:error, Error.usage("invalid value for #{var}: #{reason}", %{env: var})}
  end

  defp validate_options(given, options) do
    schema = Enum.map(options, &nimble_entry/1)

    case NimbleOptions.validate(given, schema) do
      {:ok, opts} -> {:ok, opts}
      {:error, error} -> {:error, nimble_error(error)}
    end
  end

  defp nimble_entry({name, opts}) do
    type = nimble_type(opts[:type])
    type = if opts[:keep], do: {:list, type}, else: type
    entry = [type: type]

    {name,
     if(Keyword.has_key?(opts, :default), do: entry ++ [default: opts[:default]], else: entry)}
  end

  defp nimble_type(type) when type in [:boolean, :string, :pos_integer, :non_neg_integer],
    do: type

  defp nimble_type(type), do: {:custom, __MODULE__, :cast, [type]}

  defp nimble_error(%NimbleOptions.ValidationError{key: key, message: message}) do
    flag = flag_name(key)

    message =
      String.replace(
        message,
        "invalid value for #{inspect(key)} option",
        "invalid value for #{flag}"
      )

    message =
      String.replace(
        message,
        "invalid list in #{inspect(key)} option",
        "invalid value for #{flag}"
      )

    Error.usage(message, %{option: flag})
  end

  @doc false
  # NimbleOptions custom-type entry point: `cast(value, type)`.
  @spec cast(term(), term()) :: {:ok, term()} | {:error, String.t()}
  def cast(value, type) when is_tuple(type) or is_atom(type), do: do_cast(type, value)

  defp do_cast({:enum, choices}, value), do: cast_enum(value, choices)
  defp do_cast(:duration, value), do: cast_duration(value)
  defp do_cast(:run_ref, value), do: cast_run_ref(value)
  defp do_cast(:string, value), do: {:ok, value}

  @doc "Casts an enum value given as a string (or already an atom) to one of `choices`."
  @spec cast_enum(String.t() | atom(), [atom()]) :: {:ok, atom()} | {:error, String.t()}
  def cast_enum(value, choices) do
    case Enum.find(choices, &(&1 == value or Atom.to_string(&1) == value)) do
      nil ->
        {:error,
         "expected one of #{Enum.map_join(choices, ", ", &Atom.to_string/1)}, got: #{value}"}

      choice ->
        {:ok, choice}
    end
  end

  @doc "Casts `250ms`, `90s`, `5m`, `1h` or `0` to milliseconds."
  @spec cast_duration(String.t() | non_neg_integer()) ::
          {:ok, non_neg_integer()} | {:error, String.t()}
  def cast_duration(ms) when is_integer(ms) and ms >= 0, do: {:ok, ms}
  def cast_duration("0"), do: {:ok, 0}

  def cast_duration(value) when is_binary(value) do
    case Regex.run(@duration, value) do
      [_, amount, unit] -> {:ok, String.to_integer(amount) * Map.fetch!(@unit_ms, unit)}
      nil -> {:error, "expected a duration such as 90s, 5m or 1h, got: #{value}"}
    end
  end

  @doc "Casts `latest`, `latest~N` or a run id to `{:latest, n}` or `{:id, id}`."
  @spec cast_run_ref(String.t() | tuple()) ::
          {:ok, {:latest, non_neg_integer()} | {:id, String.t()}} | {:error, String.t()}
  def cast_run_ref({:latest, n} = ref) when is_integer(n) and n >= 0, do: {:ok, ref}
  def cast_run_ref({:id, _} = ref), do: {:ok, ref}
  def cast_run_ref("latest"), do: {:ok, {:latest, 0}}

  def cast_run_ref(value) when is_binary(value) do
    cond do
      Regex.match?(~r/\Alatest~\d+\z/, value) ->
        {:ok, {:latest, value |> String.replace_prefix("latest~", "") |> String.to_integer()}}

      Regex.match?(@run_id, value) ->
        {:ok, {:id, value}}

      true ->
        {:error, "expected latest, latest~N or a run id, got: #{value}"}
    end
  end

  defp check_exclusive(opts, groups) do
    Enum.reduce_while(groups, :ok, fn group, :ok ->
      case Enum.filter(group, &present?(opts, &1)) do
        [first, second | _] ->
          message = "#{flag_name(first)} and #{flag_name(second)} cannot be combined"
          {:halt, {:error, Error.usage(message)}}

        _ ->
          {:cont, :ok}
      end
    end)
  end

  defp present?(opts, name), do: opts[name] not in [nil, false, []]

  defp check_positional(args, {min, max}) do
    count = length(args)

    if count >= min and (max == :infinity or count <= max) do
      :ok
    else
      {:error, Error.usage("expected #{expected(min, max)}, got #{count}")}
    end
  end

  defp expected(0, 0), do: "no arguments"
  defp expected(n, n), do: plural(n)
  defp expected(min, :infinity), do: "at least #{plural(min)}"
  defp expected(min, max), do: "#{min} to #{max} arguments"

  defp plural(1), do: "1 argument"
  defp plural(n), do: "#{n} arguments"

  @doc """
  The output format asked for in raw `argv` or by `JUGGERNAUT_FORMAT`, read without
  validating anything else, so an error in parsing can still be reported in that format.
  Only the formats the task's `spec` offers count (a task without `--format` offers only
  `:human`), so a parse error and an error while running are reported alike. Anything
  else is `:human`.
  """
  @spec requested_format([String.t()], %{String.t() => String.t()}, spec()) :: atom()
  def requested_format(argv, env, spec) do
    value = format_from_argv(argv) || Map.get(env, "JUGGERNAUT_FORMAT")

    case cast_enum(value || "", offered_formats(spec)) do
      {:ok, format} -> format
      {:error, _} -> :human
    end
  end

  defp offered_formats(spec) do
    case spec |> Keyword.fetch!(:options) |> Keyword.get(:format, []) |> Keyword.get(:type) do
      {:enum, choices} -> choices
      _ -> [:human]
    end
  end

  defp format_from_argv(["--format", value | _]), do: value
  defp format_from_argv(["--format=" <> value | _]), do: value
  defp format_from_argv([_ | rest]), do: format_from_argv(rest)
  defp format_from_argv([]), do: nil

  @doc "Markdown lines documenting the flags of `spec`, for a task's `@moduledoc`."
  @spec docs(spec()) :: String.t()
  def docs(spec) do
    spec
    |> Keyword.fetch!(:options)
    |> Enum.map_join("\n", &doc_line/1)
  end

  defp doc_line({name, opts}) do
    text =
      [opts[:doc], default_doc(opts), env_doc(opts[:env]), opts[:keep] && "Repeatable."]
      |> Enum.filter(&is_binary/1)
      |> Enum.join(" ")

    usage = "  * `#{usage(name, opts)}`"
    if text == "", do: usage, else: usage <> " - " <> text
  end

  defp usage(name, opts) do
    case {opts[:type], opts[:default]} do
      {:boolean, true} -> "--no-" <> dasherize(name)
      {:boolean, _} -> flag_name(name)
      {{:enum, choices}, _} -> "#{flag_name(name)} #{Enum.join(choices, "|")}"
      {type, _} -> "#{flag_name(name)} #{opts[:value] || placeholder(type)}"
    end
  end

  defp placeholder(type) when type in [:pos_integer, :non_neg_integer], do: "N"
  defp placeholder(:duration), do: "DURATION"
  defp placeholder(:run_ref), do: "RUN"
  defp placeholder(:string), do: "VALUE"

  defp default_doc(opts) do
    case {opts[:type], Keyword.fetch(opts, :default)} do
      {:boolean, _} -> nil
      {_, {:ok, value}} -> "Default: `#{value}`."
      {_, :error} -> nil
    end
  end

  defp env_doc(nil), do: nil
  defp env_doc(var), do: "Or set `#{var}`."

  defp flag_name(name), do: "--" <> dasherize(name)
  defp dasherize(name), do: name |> Atom.to_string() |> String.replace("_", "-")
end
