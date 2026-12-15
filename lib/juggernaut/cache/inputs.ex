defmodule Juggernaut.Cache.Inputs do
  @moduledoc """
  What the result cache's globals were made of when it was last written
  (`cache/results/inputs.json`), so a run whose globals differ can say why its cache
  missed (`summary.reused.miss.globals`, design notes §7.3).

  The globals (`Juggernaut.Cache.globals_of/4`) are one digest: a change anywhere in
  them drops every cached result. This file keeps their parts: the config fingerprint,
  the coverage index's globals (`mix.lock`, `config/` and the test support files, one
  digest), the files under `priv/` and the data files of `cache_inputs`, each with a
  short hash, the `cache_env` variables, each with a short hash of its value (never the
  value), and the protocols the sandbox was compiled with, each with a short hash of its
  implementations (`Juggernaut.Cache.protocols/1`), so `changed/3` can name what dropped
  the cache. It also keeps the code that ran as the workers started, as a recorded
  footprint (`boot`, `Juggernaut.Engine.Reuse`): the next run checks it before any lookup;
  and a short hash of the code each test file runs as it loads, outside its tests
  (`loads`, `Juggernaut.Cache.Footprint.loads/1`), for the files that have such code.
  When a write started the cache over under other globals than the run looked up
  (`restarted`), it keeps why.
  """

  alias Juggernaut.Store

  @format 1
  @file_name "inputs.json"
  @listed 5

  @type t :: %{
          globals: String.t(),
          config: String.t() | nil,
          index: String.t(),
          priv: %{String.t() => String.t()},
          data: %{String.t() => String.t()},
          env: %{String.t() => String.t()},
          protocols: %{String.t() => String.t()},
          boot: Juggernaut.Cache.Footprint.recorded(),
          loads: %{String.t() => String.t()},
          restarted: String.t() | nil
        }

  @doc """
  The inputs of `globals`: its parts, with files (and the `cache_env` variables and the
  protocols) as `{name, sha}` pairs, and the footprint of the code that ran as the
  workers started.
  """
  @spec new(
          String.t(),
          String.t() | nil,
          String.t(),
          [{String.t(), String.t()}],
          [{String.t(), String.t()}],
          [{String.t(), String.t()}],
          [{String.t(), String.t()}],
          Juggernaut.Cache.Footprint.recorded()
        ) :: t()
  def new(globals, config, index, priv, data, env \\ [], protocols \\ [], boot \\ %{}) do
    %{
      globals: globals,
      config: config,
      index: index,
      priv: short(priv),
      data: short(data),
      env: short(env),
      protocols: short(protocols),
      boot: boot,
      loads: %{},
      restarted: nil
    }
  end

  @doc """
  `inputs` with the code that test files run as they load (`{test file, sha}` pairs, for
  the files that have such code).
  """
  @spec with_loads(t(), [{String.t(), String.t()}]) :: t()
  def with_loads(inputs, loads), do: %{inputs | loads: short(loads)}

  @doc """
  `inputs`, under which a write started the cache over, without the results looked up
  under `looked_up`, with the reason (`changed/3`) for the next run to give.
  """
  @spec restarted(t(), t()) :: t()
  def restarted(inputs, looked_up), do: %{inputs | restarted: changed(looked_up, inputs)}

  # 16 hex digits are enough to tell a changed file apart, and keep the file small.
  defp short(pairs), do: Map.new(pairs, fn {file, sha} -> {file, String.slice(sha, 0, 16)} end)

  @doc "The file of the inputs in the cache directory `path`."
  @spec file(Path.t()) :: Path.t()
  def file(path), do: Path.join(path, @file_name)

  @doc "Writes `inputs` into the cache directory `path` (atomically)."
  @spec write(Path.t(), t()) :: :ok | {:error, term()}
  def write(path, inputs) do
    json =
      Jason.encode!(%{
        "format" => @format,
        "globals" => inputs.globals,
        "config" => inputs.config,
        "index" => inputs.index,
        "priv" => inputs.priv,
        "data" => inputs.data,
        "env" => inputs.env,
        "protocols" => inputs.protocols,
        "boot" => inputs.boot,
        "loads" => inputs.loads,
        "restarted" => inputs.restarted
      })

    # juggernaut:ignore[string] the guard's label, named only for a write that leaves its root, which file/1 never does
    Store.write_atomic(file(path), json, root: path, caller: "the cache inputs")
  end

  @doc "The inputs last written into the cache directory `path`, or nil."
  @spec read(Path.t()) :: t() | nil
  def read(path) do
    case Store.read_json(file(path)) do
      {:ok, %{"format" => @format, "globals" => globals} = map} when is_binary(globals) ->
        %{
          globals: globals,
          config: map["config"],
          index: map["index"],
          priv: files(map["priv"]),
          data: files(map["data"]),
          env: files(map["env"]),
          protocols: files(map["protocols"]),
          boot: files(map["boot"]),
          loads: files(map["loads"]),
          restarted: if(is_binary(map["restarted"]), do: map["restarted"])
        }

      _missing_or_other ->
        nil
    end
  end

  defp files(%{} = map), do: map
  defp files(_other), do: %{}

  @doc """
  Why the cache had nothing under the `current` inputs, given those it was last written
  under (`previous`, nil when there are none), or nil when the globals are the same.
  `cached?` says whether the cache holds results under other globals: with no record of
  their inputs, they were written before 0.5.0 (or the record was removed).
  """
  @spec changed(t() | nil, t(), boolean()) :: String.t() | nil
  def changed(previous, current, cached? \\ false)

  def changed(nil, _current, false), do: "nothing has been cached yet"

  def changed(nil, _current, true),
    do:
      "the cache was written before 0.5.0 (or its inputs.json was removed), so what " <>
        "changed cannot be named; once after an upgrade from 0.4 this is expected"

  def changed(%{globals: same}, %{globals: same}, _cached?), do: nil

  def changed(previous, current, _cached?) do
    parts =
      [
        previous.config != current.config &&
          "the configuration changed (.juggernaut.exs, Juggernaut, Elixir, OTP or mix.lock)",
        previous.index != current.index && "mix.lock, config/ or the test support changed",
        files_changed("priv/ changed", previous.priv, current.priv),
        files_changed("data files changed", previous.data, current.data),
        files_changed("environment variables changed", previous.env, current.env),
        files_changed("protocol implementations changed", previous.protocols, current.protocols),
        files_changed(
          "the code that ran as the workers started changed",
          previous.boot,
          current.boot
        ),
        files_changed(
          "what the test files run as they load changed",
          previous.loads,
          current.loads
        )
      ]
      |> Enum.filter(&is_binary/1)

    case parts do
      [] -> "the cache inputs changed"
      parts -> Enum.join(parts, "; ")
    end
  end

  defp files_changed(label, previous, current) do
    names =
      (Map.keys(previous) ++ Map.keys(current))
      |> Enum.uniq()
      |> Enum.filter(&(Map.get(previous, &1) != Map.get(current, &1)))
      |> Enum.sort()

    case names do
      [] -> false
      names -> "#{label}: #{list(names)}"
    end
  end

  defp list(names) when length(names) <= @listed, do: Enum.join(names, ", ")

  defp list(names),
    do: Enum.join(Enum.take(names, @listed), ", ") <> " and #{length(names) - @listed} more"
end
