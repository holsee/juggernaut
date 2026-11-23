defmodule Juggernaut.Sandbox.Sync do
  @moduledoc """
  Mirrors the project into the sandbox incrementally (`DESIGN.md` §10.2).

  The inputs are the files under `dirs` (recursively; `_build`, `deps`, `.git`,
  `node_modules` and `.elixir_ls` directories are skipped, and so are symbolic links to
  directories) and the root `files`. Each one's wanted content is its `override` (a
  metamutant) when given, else the file itself (`mix.exs` through
  `Juggernaut.Sandbox.MixExs`). A file is written only when the wanted content differs
  from what the sandbox holds, so Mix sees only real changes; a sandbox file whose input
  is gone is deleted. The manifest (`<sandbox>.json`, format 1) records, per file, the
  hash of the content written and the size and mtime of its input: an input with the
  same size and mtime and no override is not read again.

  Reads come from the project; every write is under the sandbox, which may not be the
  project root, one of the mirrored directories, or above them.
  """

  alias Juggernaut.Error
  alias Juggernaut.Sandbox.MixExs
  alias Juggernaut.Store

  @skip ~w(_build deps .git node_modules .elixir_ls)
  @format 1

  @type report :: %{written: [String.t()], deleted: [String.t()], kept: non_neg_integer()}

  @doc """
  Syncs `root` into `sandbox`. Options: `:dirs`, `:files` (root files) and `:overrides`
  (`%{relative path => content}`).
  """
  @spec run(Path.t(), Path.t(), keyword()) :: {:ok, report()} | {:error, Error.t()}
  def run(root, sandbox, opts) do
    root = Path.expand(root)
    sandbox = Path.expand(sandbox)
    dirs = Keyword.get(opts, :dirs, [])

    with :ok <- check_place(root, sandbox, dirs) do
      overrides = Keyword.get(opts, :overrides, %{})
      inputs = inputs(root, dirs, Keyword.get(opts, :files, []))
      old = read_manifest(manifest(sandbox))
      wanted = inputs |> MapSet.new() |> MapSet.union(MapSet.new(Map.keys(overrides)))

      {entries, written} =
        wanted
        |> Enum.sort()
        |> Enum.map_reduce([], fn rel, written ->
          sync_one(rel, root, sandbox, Map.get(old, rel), Map.get(overrides, rel), written)
        end)

      deleted = old |> Map.keys() |> Enum.reject(&MapSet.member?(wanted, &1)) |> Enum.sort()
      Enum.each(deleted, &File.rm(Path.join(sandbox, &1)))
      write_manifest(manifest(sandbox), Map.new(entries))
      written = Enum.reverse(written)
      {:ok, %{written: written, deleted: deleted, kept: length(entries) - length(written)}}
    end
  end

  @doc "The manifest file of `sandbox`."
  @spec manifest(Path.t()) :: Path.t()
  def manifest(sandbox), do: sandbox <> ".json"

  defp check_place(root, sandbox, dirs) do
    mirrored = Enum.map(dirs, &Path.join(root, &1))

    if sandbox == root or inside?(root, sandbox) or
         Enum.any?(mirrored, &(sandbox == &1 or inside?(sandbox, &1))),
       do: {:error, Error.usage("the sandbox #{sandbox} must be outside the mirrored sources")},
       else: :ok
  end

  defp inside?(path, dir), do: String.starts_with?(path, dir <> "/")

  # Inputs -------------------------------------------------------------------------------

  defp inputs(root, dirs, files) do
    from_dirs = Enum.flat_map(dirs, &walk(root, &1))
    top = Enum.filter(files, &regular?(Path.join(root, &1)))
    Enum.uniq(top ++ from_dirs)
  end

  defp walk(root, rel) do
    case File.ls(Path.join(root, rel)) do
      {:ok, names} -> names |> Enum.sort() |> Enum.flat_map(&entry(root, Path.join(rel, &1), &1))
      {:error, _reason} -> []
    end
  end

  defp entry(root, rel, name) do
    case File.lstat(Path.join(root, rel)) do
      {:ok, %{type: :directory}} -> if name in @skip, do: [], else: walk(root, rel)
      {:ok, %{type: :regular}} -> [rel]
      {:ok, %{type: :symlink}} -> if regular?(Path.join(root, rel)), do: [rel], else: []
      _other -> []
    end
  end

  defp regular?(path), do: match?({:ok, %{type: :regular}}, File.stat(path))

  # One file -----------------------------------------------------------------------------

  defp sync_one(rel, root, sandbox, old, override, written) do
    source = Path.join(root, rel)
    target = Path.join(sandbox, rel)
    stat = stat(source)
    override_hash = override && hash(override)

    if unchanged_input?(old, stat, override_hash) and File.exists?(target) do
      {{rel, old}, written}
    else
      content = override || content(rel, source, root)
      entry = %{"hash" => hash(content), "override" => override_hash} |> Map.merge(stat)

      if holds?(old, entry, target, content) do
        {{rel, entry}, written}
      else
        :ok = write(target, content)
        {{rel, entry}, [rel | written]}
      end
    end
  end

  # Whether the sandbox file already holds `content`: by the manifest's hash and the size,
  # or, with no manifest entry (a first sync, a lost manifest), by reading it.
  defp holds?(nil, _entry, target, content), do: File.read(target) == {:ok, content}

  defp holds?(old, entry, target, content),
    do: old["hash"] == entry["hash"] and same_size?(target, content)

  defp unchanged_input?(nil, _stat, _override_hash), do: false

  defp unchanged_input?(old, stat, override_hash) do
    old["size"] == stat["size"] and old["mtime"] == stat["mtime"] and
      old["override"] == override_hash and (override_hash == nil or old["hash"] == override_hash)
  end

  defp stat(path) do
    case File.stat(path, time: :posix) do
      {:ok, %{size: size, mtime: mtime}} -> %{"size" => size, "mtime" => mtime}
      {:error, _reason} -> %{"size" => nil, "mtime" => nil}
    end
  end

  defp content("mix.exs", source, root), do: source |> File.read!() |> MixExs.rewrite(root)
  defp content(_rel, source, _root), do: File.read!(source)

  defp same_size?(target, content) do
    match?({:ok, %{size: size}} when size == byte_size(content), File.stat(target))
  end

  # Mix looks at a file again only when its mtime or size differs from what it recorded,
  # so a same-size rewrite within the same second must still move the mtime
  # (docs/dependencies/mix-compile.md). Any different value will do, an earlier one too.
  defp write(target, content) do
    before = mtime(target)

    with :ok <- Store.write_atomic(target, content) do
      if before != nil and mtime(target) == before,
        do: File.touch(target, before - 1),
        else: :ok
    end
  end

  defp mtime(path) do
    case File.stat(path, time: :posix) do
      {:ok, %{mtime: mtime}} -> mtime
      {:error, _reason} -> nil
    end
  end

  defp hash(content), do: :crypto.hash(:sha256, content) |> Base.encode16(case: :lower)

  # Manifest -----------------------------------------------------------------------------

  defp read_manifest(path) do
    case Store.read_json(path) do
      {:ok, %{"format" => @format, "files" => files}} when is_map(files) -> files
      _missing_or_other -> %{}
    end
  end

  defp write_manifest(path, files) do
    :ok = Store.write_atomic(path, Jason.encode!(%{"format" => @format, "files" => files}))
  end
end
