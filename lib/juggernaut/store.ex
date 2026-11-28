defmodule Juggernaut.Store do
  @moduledoc """
  The files Juggernaut keeps under `_build/juggernaut/` (design notes §7).

  This is the API the views read from:

    * `Juggernaut.Store.Layout` - the directory, its layout version and its paths;
    * `Juggernaut.Store.Runs` - `write/2`, `load/2` and `list/1` of whole runs;
    * `Juggernaut.Store.History` - the append-only `history/runs.ndjson`;
    * `Juggernaut.Store.Lock` - the checkout lock.

  Every JSON file carries `"format"`. Whole-file writes go through `write_atomic/2`
  (a temporary file in the same directory, then a rename).
  """

  @dir "_build/juggernaut"

  @doc "The store root of the project at `project_root`."
  @spec root(Path.t()) :: Path.t()
  def root(project_root \\ File.cwd!()), do: Path.join(project_root, @dir)

  @doc """
  Writes `contents` to `path` atomically: a temporary file in the same directory, then
  `File.rename/2`. Parent directories are created.

  With `mode: mode` the temporary file is created empty and given `mode` before
  `contents` are written to it, so the contents are never readable with wider
  permissions, at the temporary path or the final one (for secrets such as the server's
  token).
  """
  @spec write_atomic(Path.t(), iodata(), keyword()) :: :ok | {:error, File.posix()}
  def write_atomic(path, contents, opts \\ []) do
    tmp = "#{path}.tmp-#{System.unique_integer([:positive])}"

    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- restrict(tmp, opts[:mode]),
         :ok <- File.write(tmp, contents) do
      rename(tmp, path)
    else
      {:error, _reason} = error ->
        File.rm(tmp)
        error
    end
  end

  defp restrict(_tmp, nil), do: :ok

  defp restrict(tmp, mode) do
    with :ok <- File.write(tmp, ""), do: File.chmod(tmp, mode)
  end

  defp rename(tmp, path) do
    case File.rename(tmp, path) do
      :ok ->
        :ok

      {:error, _} = error ->
        File.rm(tmp)
        error
    end
  end

  @doc "Reads and decodes a JSON file (string keys)."
  @spec read_json(Path.t()) :: {:ok, term()} | {:error, String.t()}
  def read_json(path) do
    with {:ok, contents} <- read(path) do
      decode_json(contents, path)
    end
  end

  defp read(path) do
    case File.read(path) do
      {:ok, contents} -> {:ok, contents}
      {:error, reason} -> {:error, "cannot read #{path}: #{:file.format_error(reason)}"}
    end
  end

  defp decode_json(contents, path) do
    case Jason.decode(contents) do
      {:ok, term} -> {:ok, term}
      {:error, error} -> {:error, "invalid JSON in #{path}: #{Exception.message(error)}"}
    end
  end
end
