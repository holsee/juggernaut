defmodule Juggernaut.Cache.Shard do
  @moduledoc """
  The result cache on disk (design notes §7.3): one compact JSON file per mutated source
  file, under a directory named for the cache's globals.

      cache/results/g-<16 hex of the globals' sha>/<16 hex of the file's sha>.json

  A shard holds the entries of the mutants of one source file, with what entries share
  written once and referred to by index:

    * `sources` - `[file, content sha, [[function key, hash], ...]]`: each footprint file
      at one content, with the functions any entry recorded in it. An entry's
      `footprint` is `[[source index, [function index, ...]], ...]`;
    * `test_files` - `[file, hash]`: an entry's `tests` is `[index, ...]`;
    * `tests` - `[id, module, name, file, line]`: a result's `tests` (and `killed_by`) is
      `[[index, duration_ms, outcome], ...]`.

  Reading a shard gives back exactly the entries written (`encode/3`, `read/2`). The
  single-file cache this replaces held each entry's footprint hashes, file shas and
  test references in full, once per entry, and was rewritten whole on every run
  (157 MB on a large Phoenix app); a shard is rewritten only when its file's entries
  change.
  """

  alias Juggernaut.Cache.Footprint
  alias Juggernaut.FileGuard
  alias Juggernaut.Store

  @format 2
  @prefix "g-"

  @doc "The directory of the shards written under `globals`, inside the cache `path`."
  @spec dir(Path.t(), String.t()) :: Path.t()
  def dir(path, globals), do: Path.join(path, @prefix <> short(globals))

  @doc "The shard of source `file` in `dir`."
  @spec path(Path.t(), String.t()) :: Path.t()
  def path(dir, file), do: Path.join(dir, short(file) <> ".json")

  @doc "The shard paths in `dir` of `files`, or every shard there with `:all`."
  @spec paths(Path.t(), [String.t()] | :all) :: [Path.t()]
  def paths(dir, :all), do: dir |> Path.join("*.json") |> Path.wildcard()
  def paths(dir, files), do: files |> Enum.uniq() |> Enum.map(&path(dir, &1))

  defp short(value), do: value |> Footprint.sha() |> binary_part(0, 16)

  @doc """
  Whether the cache `path` holds results under any globals: a shard directory, or the
  format 1 file (`path` with `.json`).
  """
  @spec cached?(Path.t()) :: boolean()
  def cached?(path) do
    dirs = path |> Path.join(@prefix <> "*") |> Path.wildcard()
    Enum.any?(dirs, &File.dir?/1) or File.regular?(path <> ".json")
  end

  @doc """
  Removes, from the cache `path`, every shard directory but `keep`, and the format 1
  file (`path` with `.json`): what other globals wrote can never be read again.
  """
  @spec prune(Path.t(), Path.t()) :: :ok
  def prune(path, keep) do
    path
    |> Path.join(@prefix <> "*")
    |> Path.wildcard()
    |> Enum.reject(&(&1 == keep))
    |> Enum.each(&FileGuard.rm_rf(&1, root: path, caller: "the cache"))

    _ = FileGuard.rm(path <> ".json", root: Path.dirname(path), caller: "the cache")
    :ok
  end

  @doc """
  The entries of the shard at `path` (by mutant key), or none when it is missing,
  unreadable, of another format or written under other globals.
  """
  @spec read(Path.t(), String.t()) :: %{String.t() => map()}
  def read(path, globals) do
    case Store.read_json(path) do
      {:ok, %{"format" => @format, "globals" => ^globals} = shard} -> decode(shard)
      _missing_or_other -> %{}
    end
  rescue
    # A shard whose indices do not resolve was not written by `encode/3`.
    _malformed -> %{}
  end

  @doc "The JSON of the shard of source `file`'s `entries` (by mutant key) under `globals`."
  @spec encode(String.t(), String.t(), %{String.t() => map()}) :: iodata()
  def encode(globals, file, entries) do
    pools = %{sources: %{}, test_files: pool(), tests: pool()}

    {compact, pools} =
      entries
      |> Enum.sort()
      |> Enum.map_reduce(pools, fn {key, entry}, pools ->
        {entry, pools} = compact(entry, pools)
        {{key, entry}, pools}
      end)

    Jason.encode_to_iodata!(%{
      "format" => @format,
      "globals" => globals,
      "file" => file,
      "sources" => sources(pools.sources),
      "test_files" => listed(pools.test_files),
      "tests" => listed(pools.tests),
      "entries" => Map.new(compact)
    })
  end

  defp compact(entry, pools) do
    {footprint, pools} = compact_footprint(Map.get(entry, "footprint"), pools)
    {tests, pools} = compact_test_files(Map.get(entry, "tests"), pools)
    {result, pools} = compact_result(Map.get(entry, "result"), pools)

    entry =
      entry
      |> put_present("footprint", footprint)
      |> put_present("tests", tests)
      |> put_present("result", result)

    {entry, pools}
  end

  defp put_present(entry, key, value) do
    if Map.has_key?(entry, key), do: Map.put(entry, key, value), else: entry
  end

  defp compact_footprint(%{} = footprint, pools) do
    footprint
    |> Enum.sort()
    |> Enum.map_reduce(pools, fn {file, %{"sha" => sha, "functions" => functions}}, pools ->
      {index, source} = source(pools.sources, {file, sha})

      {refs, keys} =
        functions
        |> Enum.map_reduce(source.keys, &intern(&2, &1))

      sources = Map.put(pools.sources, {file, sha}, %{source | keys: keys})
      {[index, refs], %{pools | sources: sources}}
    end)
  end

  defp compact_footprint(other, pools), do: {other, pools}

  defp source(sources, id) do
    case Map.fetch(sources, id) do
      {:ok, source} -> {source.index, source}
      :error -> {map_size(sources), %{index: map_size(sources), keys: pool()}}
    end
  end

  defp compact_test_files(%{} = tests, pools) do
    {refs, pool} =
      tests
      |> Enum.sort()
      |> Enum.map_reduce(pools.test_files, fn {file, hash}, pool -> intern(pool, [file, hash]) end)

    {refs, %{pools | test_files: pool}}
  end

  defp compact_test_files(other, pools), do: {other, pools}

  defp compact_result(%{} = result, pools) do
    {tests, pool} =
      result
      |> Map.get("tests", [])
      |> Enum.map_reduce(pools.tests, &compact_test/2)

    {killed_by, pool} =
      case Map.get(result, "killed_by") do
        %{} = test -> compact_test(test, pool)
        nil -> {nil, pool}
      end

    result =
      result
      |> put_present("tests", tests)
      |> put_present("killed_by", killed_by)

    {result, %{pools | tests: pool}}
  end

  defp compact_result(other, pools), do: {other, pools}

  defp compact_test(test, pool) do
    {index, pool} =
      intern(pool, [test["id"], test["module"], test["name"], test["file"], test["line"]])

    {[index, test["duration_ms"], test["outcome"]], pool}
  end

  defp decode(shard) do
    sources =
      shard["sources"]
      |> Enum.map(fn [file, sha, functions] -> {file, sha, List.to_tuple(functions)} end)
      |> List.to_tuple()

    test_files = List.to_tuple(shard["test_files"])
    tests = List.to_tuple(shard["tests"])

    Map.new(shard["entries"], fn {key, entry} ->
      {key, expand(entry, sources, test_files, tests)}
    end)
  end

  defp expand(entry, sources, test_files, tests) do
    entry
    |> update_present("footprint", &expand_footprint(&1, sources))
    |> update_present("tests", &expand_test_files(&1, test_files))
    |> update_present("result", &expand_result(&1, tests))
  end

  defp update_present(entry, key, fun) do
    case Map.fetch(entry, key) do
      {:ok, value} -> Map.put(entry, key, fun.(value))
      :error -> entry
    end
  end

  defp expand_footprint(refs, sources) when is_list(refs) do
    Map.new(refs, fn [index, functions] ->
      {file, sha, keys} = elem(sources, index)

      {file,
       %{
         "sha" => sha,
         "functions" =>
           Map.new(functions, fn i ->
             [key, hash] = elem(keys, i)
             {key, hash}
           end)
       }}
    end)
  end

  defp expand_footprint(other, _sources), do: other

  defp expand_test_files(refs, test_files) when is_list(refs) do
    Map.new(refs, fn i ->
      [file, hash] = elem(test_files, i)
      {file, hash}
    end)
  end

  defp expand_test_files(other, _test_files), do: other

  defp expand_result(%{} = result, tests) do
    result
    |> update_present("tests", fn refs -> Enum.map(refs, &expand_test(&1, tests)) end)
    |> update_present("killed_by", fn
      nil -> nil
      ref -> expand_test(ref, tests)
    end)
  end

  defp expand_result(other, _tests), do: other

  defp expand_test([index, duration_ms, outcome], tests) do
    [id, module, name, file, line] = elem(tests, index)

    %{
      "id" => id,
      "module" => module,
      "name" => name,
      "file" => file,
      "line" => line,
      "duration_ms" => duration_ms,
      "outcome" => outcome
    }
  end

  # An intern pool: each distinct value gets the next index.
  defp pool, do: {%{}, 0}

  defp intern({indices, next} = pool, value) do
    case Map.fetch(indices, value) do
      {:ok, index} -> {index, pool}
      :error -> {next, {Map.put(indices, value, next), next + 1}}
    end
  end

  defp listed({indices, _next}),
    do: indices |> Enum.sort_by(&elem(&1, 1)) |> Enum.map(&elem(&1, 0))

  defp sources(sources) do
    sources
    |> Enum.sort_by(fn {_id, source} -> source.index end)
    |> Enum.map(fn {{file, sha}, source} ->
      [file, sha, source.keys |> listed() |> Enum.map(&Tuple.to_list/1)]
    end)
  end
end
