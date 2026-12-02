defmodule Juggernaut.Store.History do
  @moduledoc """
  The append-only run history, `history/runs.ndjson` (design notes §7.2).

  One JSON object per finished run, appended by the controller only. `read/1` returns
  the records it understands (format 1) in file order, oldest first, and lists the lines
  it skipped and why; it never fails on old or foreign lines.

  A record (string keys): `format`, `run_id`, `started_at`, `finished_at`, `actor`,
  `commit`, `dirty`, `dirty_hash`, `base`, `lane`, `scope`, `argv`,
  `config_fingerprint`, `juggernaut`, `elixir`, `otp`, `seed`, `workers`,
  `phases` (`[{"name", "ms"}]`), `counts`, `kill_kinds`, `score`, `verdict`,
  `exit_code`, `error` (why a run ended in exit 3, else `null`), `reused` (`{"results", "recorded_ms"}`), `recycles` (a count) and
  `selection` (results per selection reason: `tests`, `file`, `suite`, `warm_first`,
  `boot`).
  Summary fields are `null` for a run without a summary.
  """

  alias Juggernaut.Error
  alias Juggernaut.FileGuard
  alias Juggernaut.Run
  alias Juggernaut.Store.Codec
  alias Juggernaut.Store.Layout

  @format 1
  @selections ["tests", "file", "suite", "warm_first", "boot"]

  @type entry :: %{String.t() => term()}
  @type skipped :: %{line: pos_integer(), reason: String.t()}

  @doc "The history record of a run."
  @spec record(Run.t()) :: entry()
  def record(%Run{} = run) do
    encoded = Codec.encode(run)
    summary = encoded["summary"] || %{}

    %{
      "format" => @format,
      "run_id" => run.id,
      "started_at" => encoded["started_at"],
      "finished_at" => encoded["finished_at"],
      "actor" => run.actor,
      "commit" => run.commit,
      "dirty" => run.dirty?,
      "dirty_hash" => run.dirty_hash,
      "base" => run.scope.ref,
      "lane" => encoded["lane"],
      "scope" => encoded["scope"]["kind"],
      "argv" => run.argv,
      "config_fingerprint" => run.config_fingerprint,
      "juggernaut" => run.version,
      "elixir" => run.elixir,
      "otp" => run.otp,
      "seed" => run.seed,
      "workers" => run.workers,
      "phases" =>
        Enum.map(run.phases, &%{"name" => Atom.to_string(&1.name), "ms" => &1.duration_ms}),
      "counts" => summary["counts"],
      "kill_kinds" => summary["kill_kinds"],
      "score" => summary["score"],
      "verdict" => summary["verdict"],
      "exit_code" => summary["exit_code"],
      "error" => summary["error"],
      "reused" => summary["reused"],
      "recycles" => length(run.recycles),
      "selection" => selection(run)
    }
  end

  defp selection(run) do
    counts = run.results |> Map.values() |> Enum.frequencies_by(&Atom.to_string(&1.selection))
    Map.new(@selections, &{&1, Map.get(counts, &1, 0)})
  end

  @doc """
  Appends the record of `run` as one line. When the file does not end with a newline (an
  earlier append was cut off), a newline is written first, so `read/1` skips the torn line
  on its own and the new record stays readable. `root` must be a prepared store
  (`Layout.check/1`).
  """
  @spec append(Path.t(), Run.t()) :: :ok | {:error, Error.t()}
  def append(root, %Run{} = run) do
    path = Layout.history_file(root)

    with :ok <- Layout.check(root),
         line = [separator(path), Jason.encode_to_iodata!(record(run)), ?\n],
         :ok <- FileGuard.append(path, line, root: root, caller: "the run history") do
      :ok
    else
      {:error, %Error{}} = error ->
        error

      {:error, reason} ->
        {:error,
         Error.infrastructure("cannot append history: #{:file.format_error(reason)}", %{
           category: "filesystem",
           retry: false
         })}
    end
  end

  # A newline when the file is non-empty and its last byte is not one.
  defp separator(path) do
    case File.open(path, [:read, :binary], &:file.pread(&1, {:eof, -1}, 1)) do
      {:ok, {:ok, byte}} when byte != "\n" -> "\n"
      _empty_missing_or_terminated -> ""
    end
  end

  @doc """
  Reads the history: `%{records: [...], skipped: [...]}`, records oldest first. A
  missing file is an empty history.
  """
  @spec read(Path.t()) :: %{records: [entry()], skipped: [skipped()]}
  def read(root) do
    case File.read(Layout.history_file(root)) do
      {:ok, contents} -> parse(contents)
      {:error, _} -> %{records: [], skipped: []}
    end
  end

  @doc "Parses history file contents (see `read/1`)."
  @spec parse(String.t()) :: %{records: [entry()], skipped: [skipped()]}
  def parse(contents) do
    {records, skipped} =
      contents
      |> String.split("\n")
      |> Enum.with_index(1)
      |> Enum.reject(fn {line, _} -> String.trim(line) == "" end)
      |> Enum.reduce({[], []}, &classify/2)

    %{records: Enum.reverse(records), skipped: Enum.reverse(skipped)}
  end

  defp classify({line, number}, {records, skipped}) do
    case check(Jason.decode(line)) do
      {:ok, record} -> {[record | records], skipped}
      {:skip, reason} -> {records, [%{line: number, reason: reason} | skipped]}
    end
  end

  defp check({:ok, %{"format" => @format, "run_id" => id} = record}) when is_binary(id),
    do: {:ok, record}

  defp check({:ok, %{"format" => format}}) when format != @format,
    do: {:skip, "unknown format #{inspect(format)}"}

  defp check({:ok, _other}), do: {:skip, "not a history record"}
  defp check({:error, _}), do: {:skip, "invalid JSON"}
end
