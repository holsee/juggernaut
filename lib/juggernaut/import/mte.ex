defmodule Juggernaut.Import.MTE do
  @moduledoc """
  Reads a mutation-testing-elements report (Mutare 0.5.1, Stryker, or our own export) as
  one side of a comparison (`mix juggernaut.compare --mutare`, design notes §3;
  deps:mutation-testing-elements).

  Statuses map to ours: `Killed` → killed (`Timeout` → killed, kind `timeout`),
  `Survived`, `NoCoverage`, `Ignored`, `CompileError` → `compile_error`, `RuntimeError` →
  `harness_error`, `Pending` → `pending`. A `Killed` mutant with a `statusReason` is
  imported as killed but flagged in doubt: Mutare writes one when the partition the mutant
  ran on failed with no mutant active. A kill in our own export keeps its test lane
  (`juggernaut.test_lane`); a kill from any other tool has none.

  A report holding `Pending` mutants was written before its run finished, so it is
  refused unless `allow_pending: true`. Mutant ids in such reports are run-local, so
  entries carry no key; `Juggernaut.Compare` pairs them by location. Nothing from the
  report becomes an atom.
  """

  alias Juggernaut.Compare
  alias Juggernaut.Error
  alias Juggernaut.Store

  @statuses %{
    "Killed" => {:killed, nil},
    "Timeout" => {:killed, :timeout},
    "Survived" => {:survived, nil},
    "NoCoverage" => {:no_coverage, nil},
    "Ignored" => {:ignored, nil},
    "CompileError" => {:compile_error, nil},
    "RuntimeError" => {:harness_error, nil},
    "Pending" => {:pending, nil}
  }

  @doc "Reads the report at `path`. Options: `allow_pending` (default `false`)."
  @spec read(Path.t(), keyword()) :: {:ok, Compare.side()} | {:error, Error.t()}
  def read(path, opts \\ []) do
    case Store.read_json(path) do
      {:ok, report} -> side(report, path, opts)
      {:error, reason} -> {:error, Error.usage(reason, %{report: path})}
    end
  end

  @doc "The comparison side of a decoded report, labelled `label`."
  @spec side(term(), String.t(), keyword()) :: {:ok, Compare.side()} | {:error, Error.t()}
  def side(report, label, opts \\ []) do
    with :ok <- check_version(report, label),
         {:ok, entries} <- entries(report["files"], label),
         :ok <- check_pending(entries, label, Keyword.get(opts, :allow_pending, false)) do
      {:ok, %{kind: :report, label: label, entries: entries, phases: [], wall_ms: nil}}
    end
  end

  defp check_version(%{"schemaVersion" => version}, label) when is_binary(version) do
    if Regex.match?(~r/\A[12](\.(0|[1-9]\d*)){0,2}\z/, version),
      do: :ok,
      else: invalid(label, "unsupported schemaVersion #{inspect(version)}")
  end

  defp check_version(_report, label), do: invalid(label, "no schemaVersion")

  defp entries(files, label) when is_map(files) do
    files
    |> Enum.sort()
    |> Enum.flat_map(fn {file, result} -> Enum.map(mutants(result), &{file, &1}) end)
    |> Enum.reduce_while({:ok, []}, fn {file, mutant}, {:ok, acc} ->
      case entry(file, mutant) do
        {:ok, entry} -> {:cont, {:ok, [entry | acc]}}
        {:error, reason} -> {:halt, invalid(label, "#{file}: #{reason}")}
      end
    end)
    |> then(fn
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      error -> error
    end)
  end

  defp entries(_files, label), do: invalid(label, "no files object")

  defp mutants(%{"mutants" => mutants}) when is_list(mutants), do: mutants
  defp mutants(_result), do: [:invalid]

  defp entry(file, %{"id" => id} = mutant) when is_binary(id) or is_integer(id),
    do: known(file, id, mutant)

  defp entry(_file, %{"id" => id}),
    do: {:error, "a mutant id is not a string: #{inspect(id)}"}

  defp entry(_file, _mutant), do: {:error, "a mutant is not an object with an id"}

  defp known(file, id, %{"mutatorName" => operator, "status" => status} = mutant)
       when is_binary(operator) and is_map_key(@statuses, status) do
    with {:ok, start, finish} <- location(mutant["location"]),
         {:ok, replacement} <- replacement(mutant["replacement"]) do
      {status, kill_kind} = Map.fetch!(@statuses, status)
      {line, column} = start

      {:ok,
       %{
         id: "##{id}",
         key: nil,
         file: file,
         line: line,
         column: column,
         end: finish,
         operator: operator,
         variant: nil,
         replacement: replacement,
         status: status,
         kill_kind: kill_kind,
         test_lane: test_lane(status, mutant["juggernaut"]),
         duration_ms: duration(mutant["duration"]),
         reused?: false,
         core?: false,
         doubt?: status == :killed and is_binary(mutant["statusReason"])
       }}
    end
  end

  defp known(_file, id, _mutant),
    do: {:error, "mutant #{inspect(id)} lacks mutatorName or a known status"}

  # Our own export carries a kill's test lane in its `juggernaut` object; nothing else does.
  defp test_lane(:killed, %{"test_lane" => "integration"}), do: :integration
  defp test_lane(:killed, %{"test_lane" => "unit"}), do: :unit
  defp test_lane(_status, _extension), do: nil

  defp replacement(nil), do: {:ok, ""}
  defp replacement(text) when is_binary(text), do: {:ok, text}

  defp replacement(other),
    do: {:error, "a mutant replacement is not a string: #{inspect(other)}"}

  defp location(%{"start" => start, "end" => finish}) do
    with {:ok, start} <- position(start), {:ok, finish} <- position(finish) do
      {:ok, start, finish}
    end
  end

  defp location(_location), do: {:error, "a mutant has no location"}

  defp position(%{"line" => line, "column" => column})
       when is_integer(line) and is_integer(column),
       do: {:ok, {line, column}}

  defp position(_position), do: {:error, "a mutant location has no line and column"}

  defp duration(ms) when is_integer(ms) and ms >= 0, do: ms
  defp duration(ms) when is_float(ms) and ms >= 0, do: round(ms)
  defp duration(_ms), do: 0

  defp check_pending(entries, label, allow?) do
    case Enum.count(entries, &(&1.status == :pending)) do
      0 ->
        :ok

      _n when allow? ->
        :ok

      n ->
        {:error,
         Error.usage(
           "#{label} has #{n} Pending mutants (written before its run finished); " <>
             "pass --allow-pending to compare it anyway",
           %{report: label, pending: n}
         )}
    end
  end

  defp invalid(label, reason),
    do:
      {:error,
       Error.usage("#{label} is not a readable mutation-testing-elements report: #{reason}", %{
         report: label
       })}
end
