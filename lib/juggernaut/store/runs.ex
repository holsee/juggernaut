defmodule Juggernaut.Store.Runs do
  @moduledoc """
  Whole runs on disk: `runs/<run_id>/run.json` and `runs/<run_id>/mutants.ndjson`
  (design notes §7).

  `run.json` is the `Juggernaut.Run` without mutants and results. Each line of
  `mutants.ndjson` is `{"format": 1, "mutant": ..., "result": ...}` in mutant order
  (`result` is `null` for a mutant without one). Both files are written atomically, and
  `mutants.ndjson` first: `run.json` is the commit marker. A run is listed only once its
  `run.json` exists, so an interrupted write never shows as a run, and a listed run whose
  `mutants.ndjson` is missing is an error rather than a run without mutants.
  """

  alias Juggernaut.Error
  alias Juggernaut.Run
  alias Juggernaut.Store
  alias Juggernaut.Store.Codec
  alias Juggernaut.Store.Layout

  @format 1
  @run_id ~r/\A\d{8}T\d{6}Z-[0-9a-f]{4,}\z/

  @type ref :: {:latest, non_neg_integer()} | {:id, String.t()} | String.t()

  @doc "Writes a run's files under `root`, which must be a prepared store (`Layout.check/1`)."
  @spec write(Path.t(), Run.t()) :: :ok | {:error, Error.t()}
  def write(root, %Run{id: id} = run) do
    run_json = Jason.encode_to_iodata!(Codec.encode(run), pretty: true)
    lines = Enum.map(run.mutants, &[mutant_line(&1, run.results), ?\n])

    with :ok <- Layout.check(root),
         guard = [root: root, caller: "the run record"],
         :ok <- Store.write_atomic(Layout.mutants_file(root, id), lines, guard),
         :ok <- Store.write_atomic(Layout.run_file(root, id), run_json, guard) do
      :ok
    else
      {:error, %Error{}} = error ->
        error

      {:error, reason} ->
        {:error,
         Error.infrastructure("cannot write run #{id}: #{:file.format_error(reason)}", %{
           category: "filesystem",
           retry: false
         })}
    end
  end

  defp mutant_line(mutant, results) do
    result = Map.get(results, mutant.id)

    Jason.encode_to_iodata!(%{
      "format" => @format,
      "mutant" => Codec.encode(mutant),
      "result" => result && Codec.encode(result)
    })
  end

  @doc "Run ids under `root` that have a `run.json`, newest first."
  @spec list(Path.t()) :: [String.t()]
  def list(root) do
    case File.ls(Layout.runs_dir(root)) do
      {:ok, names} ->
        names
        |> Enum.filter(&(Regex.match?(@run_id, &1) and File.regular?(Layout.run_file(root, &1))))
        |> Enum.sort(:desc)

      {:error, _} ->
        []
    end
  end

  @doc """
  Resolves a run reference to a run id: `{:latest, n}` is the n-th newest (0 = newest),
  `{:id, id}` or a bare id must exist. Unknown: a usage error (exit 2).
  """
  @spec resolve(Path.t(), ref()) :: {:ok, String.t()} | {:error, Error.t()}
  def resolve(root, {:latest, n}) do
    case Enum.at(list(root), n) do
      nil -> {:error, Error.usage(latest_message(n), %{run: "latest~#{n}"})}
      id -> {:ok, id}
    end
  end

  def resolve(root, {:id, id}), do: resolve(root, id)

  def resolve(root, id) when is_binary(id) do
    if id in list(root),
      do: {:ok, id},
      else: {:error, Error.usage("unknown run #{id}", %{run: id})}
  end

  defp latest_message(0), do: "no runs recorded yet"
  defp latest_message(n), do: "no run latest~#{n}: fewer than #{n + 1} runs recorded"

  @doc "Loads a whole run (mutants and results included)."
  @spec load(Path.t(), ref()) :: {:ok, Run.t()} | {:error, Error.t()}
  def load(root, ref) do
    with {:ok, id} <- resolve(root, ref),
         {:ok, map} <- read_run(root, id),
         {:ok, run} <- decode_run(map, id),
         {:ok, pairs} <- read_mutants(root, id) do
      {:ok, attach(run, pairs)}
    end
  end

  @doc """
  Loads the newest run that was scored: one that was not ended by an infrastructure
  error (its `summary.error` is `null`). A run ended that way (exit 3) is recorded for
  `profile`, `history` and `report`, but it stopped part way and holds few or no results,
  so the previous killers, `check` and `triage` read the last scored run instead
  (design notes §7.2). A run that finished with verdict `error` because some mutants are
  `harness_error` is scored: it holds all its results, and its ids are the ones the user
  just saw. None: a usage error (exit 2).
  """
  @spec load_scored(Path.t()) :: {:ok, Run.t()} | {:error, Error.t()}
  def load_scored(root) do
    case scored_id(root) do
      nil -> {:error, Error.usage("no scored run recorded yet")}
      id -> load(root, id)
    end
  end

  @doc "The id of the run `load_scored/1` loads, or `nil` when there is none."
  @spec scored_id(Path.t()) :: String.t() | nil
  def scored_id(root), do: Enum.find(list(root), &scored?(root, &1))

  defp scored?(root, id) do
    case read_run(root, id) do
      {:ok, %{"summary" => %{"error" => message}}} -> is_nil(message)
      {:ok, _run} -> true
      {:error, _unreadable} -> false
    end
  end

  defp read_run(root, id) do
    case Store.read_json(Layout.run_file(root, id)) do
      {:ok, map} -> {:ok, map}
      {:error, reason} -> {:error, Error.usage("cannot read run #{id}: #{reason}")}
    end
  end

  defp decode_run(%{"format" => @format} = map, id) do
    case Codec.decode(:run, map) do
      {:ok, run} -> {:ok, run}
      {:error, reason} -> {:error, Error.usage("cannot read run #{id}: #{reason}")}
    end
  end

  defp decode_run(map, id) do
    {:error,
     Error.usage(
       "run #{id} has format #{inspect(map["format"])}; this Juggernaut reads format #{@format}"
     )}
  end

  defp read_mutants(root, id) do
    path = Layout.mutants_file(root, id)

    if File.regular?(path) do
      path
      |> File.stream!()
      |> Stream.with_index(1)
      |> Enum.reduce_while({:ok, []}, &line(&1, &2, id))
      |> reverse()
    else
      {:error, Error.usage("run #{id} has no mutants.ndjson; its files are incomplete")}
    end
  end

  defp line({text, number}, {:ok, acc}, id) do
    case decode_line(text) do
      {:ok, pair} ->
        {:cont, {:ok, [pair | acc]}}

      {:error, reason} ->
        {:halt, {:error, Error.usage("run #{id} mutants line #{number}: #{reason}")}}
    end
  end

  defp reverse({:ok, acc}), do: {:ok, Enum.reverse(acc)}
  defp reverse(error), do: error

  defp decode_line(text) do
    with {:ok, %{"format" => @format, "mutant" => m} = map} <- Jason.decode(text),
         {:ok, mutant} <- Codec.decode(:mutant, m),
         {:ok, result} <- decode_result(map["result"]) do
      {:ok, {mutant, result}}
    else
      {:ok, _other} -> {:error, "unknown format"}
      {:error, %Jason.DecodeError{} = e} -> {:error, Exception.message(e)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp decode_result(nil), do: {:ok, nil}
  defp decode_result(map), do: Codec.decode(:result, map)

  defp attach(run, pairs) do
    results = for {mutant, result} <- pairs, result, into: %{}, do: {mutant.id, result}
    %{run | mutants: Enum.map(pairs, &elem(&1, 0)), results: results}
  end
end
