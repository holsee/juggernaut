defmodule Juggernaut.Sandbox.Sync do
  @moduledoc """
  Mirrors a directory into the sandbox incrementally (design notes §10.2).

  The inputs are the files under `dirs` (recursively; directories named in `:skip`, by
  default `_build`, `deps`, `.git`, `node_modules` and `.elixir_ls`, are left out, and
  so are symbolic links to directories) and the root `files`. Each one's wanted content
  is its `override` (a metamutant) when given, else the file itself (`mix.exs` through
  `Juggernaut.Sandbox.MixExs`). A file is written only when the wanted content differs
  from what the sandbox holds, so Mix sees only real changes, and every sandbox file with
  no input is deleted. Those are found by walking the sandbox with the same skips (unless
  `prune: false`), so a lost manifest, or a file a test or a mutant wrote, never stays
  behind.

  Every mirrored file gets its input's permission bits (an override gets the bits of
  the file it replaces), so a script a test runs stays executable, and a change of mode
  alone is mirrored too.

  The manifest (`<sandbox>.json`, format 3) records, per file, the hash of the content
  written, the size, mtime and mode of its input, and the size, mtime and mode the
  sandbox file had after the sync. An input with the same size, mtime and mode and no
  override, whose sandbox file still has its recorded size, mtime and mode, is not read
  again. A sandbox file changed since (by a test or a mutant run with the sandbox as
  working directory) is read, compared and restored. Known limit: a same-size change within the second of the sync
  is not seen, because mtimes are in seconds.

  Reads come from the source directory; every write is under the sandbox, which may not
  be the source root, one of the mirrored directories, or above them, nor anywhere under
  the source root except below a skipped directory (such as `_build`): every file git
  lists is an input, so a sandbox elsewhere in the tree would be mirrored into itself.
  """

  alias Juggernaut.Error
  alias Juggernaut.FileGuard
  alias Juggernaut.Sandbox.MixExs
  alias Juggernaut.Store

  @skip ~w(_build deps .git node_modules .elixir_ls)
  @format 3

  @type report :: %{written: [String.t()], deleted: [String.t()], kept: non_neg_integer()}

  @doc """
  Syncs `root` into `sandbox`. Options: `:dirs`, `:files` (root files), `:overrides`
  (`%{relative path => content}`) `:skip` (directory names left out, default `#{inspect(@skip)}`) and
  `:prune` (default `true`; `false` deletes only files the manifest names, leaving files
  others wrote in the sandbox, such as a dependency's build output) and `:cwd` (the working
  directory the sandbox may not hold, default this VM's). `:file_guard` is the module its
  removals go through, default `Juggernaut.FileGuard` (for tests, as `Juggernaut.Store.Lock`
  takes it).
  """
  @spec run(Path.t(), Path.t(), keyword()) :: {:ok, report()} | {:error, Error.t()}
  def run(root, sandbox, opts) do
    root = Path.expand(root)
    sandbox = Path.expand(sandbox)
    dirs = Keyword.get(opts, :dirs, [])
    skip = Keyword.get(opts, :skip, @skip)

    cwd = Keyword.get_lazy(opts, :cwd, &File.cwd!/0)
    guard = [root: sandbox, caller: "the sandbox sync", cwd: cwd]
    fs = file_guard(opts)

    with :ok <- check_cwd(sandbox, cwd),
         :ok <- check_place(root, sandbox, dirs, skip) do
      overrides = Keyword.get(opts, :overrides, %{})
      inputs = inputs(root, dirs, Keyword.get(opts, :files, []), skip)
      old = read_manifest(manifest(sandbox))
      wanted = inputs |> MapSet.new() |> MapSet.union(MapSet.new(Map.keys(overrides)))

      {entries, written} =
        wanted
        |> Enum.sort()
        |> Enum.map_reduce([], fn rel, written ->
          sync_one(
            rel,
            {root, sandbox, guard, fs},
            Map.get(old, rel),
            Map.get(overrides, rel),
            written
          )
        end)

      on_disk = if Keyword.get(opts, :prune, true), do: list(sandbox, "", skip), else: []
      deleted = stale(old, on_disk, wanted)
      Enum.each(deleted, &delete(&1, sandbox, guard, fs))
      write_manifest(manifest(sandbox), Map.new(entries), cwd)
      # juggernaut:ignore[collection_arity] built over sorted paths, reversed it is sorted
      written = Enum.reverse(written)
      {:ok, %{written: written, deleted: deleted, kept: length(entries) - length(written)}}
    end
  catch
    {:refused, error} -> {:error, error}
  end

  @doc """
  Puts back `files` (relative to `sandbox`) from `root` as a sync would, each written
  whatever the sandbox holds now (a file lost, or changed in place, by a job), with the
  same `:overrides` as the sync that made the sandbox; the manifest keeps its other
  entries. Files the manifest does not name, or whose input is gone, are left out.
  `{:ok, written}` or the refusal of a write (`Juggernaut.FileGuard`). Options: `:overrides`,
  `:cwd` and `:file_guard`, as for `run/3`.
  """
  @spec restore(Path.t(), Path.t(), [String.t()], keyword()) ::
          {:ok, [String.t()]} | {:error, Error.t()}
  def restore(root, sandbox, files, opts \\ []) do
    root = Path.expand(root)
    sandbox = Path.expand(sandbox)
    cwd = Keyword.get_lazy(opts, :cwd, &File.cwd!/0)
    guard = [root: sandbox, caller: "the sandbox restore", cwd: cwd]
    fs = file_guard(opts)
    overrides = Keyword.get(opts, :overrides, %{})
    old = read_manifest(manifest(sandbox))

    {entries, written} =
      files
      |> Enum.filter(&(Map.has_key?(old, &1) and restorable?(root, &1, overrides)))
      |> Enum.map_reduce([], fn rel, written ->
        # No old entry: the sandbox file is read and compared, never trusted by its stat.
        sync_one(rel, {root, sandbox, guard, fs}, nil, Map.get(overrides, rel), written)
      end)

    write_manifest(manifest(sandbox), Map.merge(old, Map.new(entries)), cwd)
    {:ok, Enum.reverse(written)}
  catch
    {:refused, error} -> {:error, error}
  end

  defp restorable?(root, rel, overrides),
    do: Map.has_key?(overrides, rel) or regular?(Path.join(root, rel))

  @doc "The hash of each file the last sync of `sandbox` wrote or kept, by relative path."
  @spec hashes(Path.t()) :: %{String.t() => String.t()}
  def hashes(sandbox) do
    sandbox
    |> Path.expand()
    |> manifest()
    |> read_manifest()
    |> Map.new(fn {rel, e} -> {rel, e["hash"]} end)
  end

  @doc "The hash a sync records for `content`."
  @spec hash(iodata()) :: String.t()
  def hash(content), do: :crypto.hash(:sha256, content) |> Base.encode16(case: :lower)

  # A stale file goes; one under a directory a test made a link goes with the link, never
  # through it. A file already gone is no error.
  defp delete(rel, sandbox, guard, fs) do
    unlink_dirs(rel, guard, fs)
    guarded!(fs.rm(Path.join(sandbox, rel), guard))
  end

  # The module the sync removes files through: `Juggernaut.FileGuard`, or a test's stand-in
  # (`:file_guard`, as `Juggernaut.Store.Lock` takes it), so a test can fail a removal.
  defp file_guard(opts), do: Keyword.get(opts, :file_guard, FileGuard)

  # A refused operation stops the sync: nothing more is written.
  # (A caller that raises on a file error matches that first and hands the rest here: a
  # call made only with a refusal never returns, which Dialyzer reports as a failing call.)
  defp guarded!(:ok), do: :ok
  defp guarded!({:error, %Error{} = refused}), do: throw({:refused, refused})
  defp guarded!({:error, _posix}), do: :ok

  @doc "The manifest file of `sandbox`."
  @spec manifest(Path.t()) :: Path.t()
  def manifest(sandbox), do: sandbox <> ".json"

  @doc "The directory names a sync leaves out by default."
  @spec skip() :: [String.t()]
  def skip, do: @skip

  # A sync replaces what its sandbox holds, so it never syncs into the directory this VM
  # runs in, or one above it. A mutation worker runs in the sandbox it boots from: a path
  # that resolves there (a mutant of `Juggernaut.Sandbox.deps_dir/1` that gives "", run
  # by a test) would delete every file of the sandbox's manifest, and every later boot
  # would fail (HOL-157).
  defp check_cwd(sandbox, cwd) do
    # By path segments, so the root (`/`) holds every directory too.
    if Enum.take(Path.split(cwd), length(Path.split(sandbox))) == Path.split(sandbox),
      do:
        {:error,
         Error.infrastructure(
           "refusing to sync into #{sandbox}: it holds this VM's working directory, " <>
             "#{cwd}, which a sync would empty",
           %{category: "sandbox", retry: false}
         )},
      else: :ok
  end

  defp check_place(root, sandbox, dirs, skip) do
    mirrored = Enum.map(dirs, &Path.join(root, &1))

    if sandbox == root or inside?(root, sandbox) or unskipped_under?(sandbox, root, skip) or
         Enum.any?(mirrored, &(sandbox == &1 or inside?(sandbox, &1))),
       do:
         {:error,
          Error.usage(
            "the sandbox #{sandbox} must be outside the mirrored sources (inside the project, only below a skipped directory such as _build)"
          )},
       else: :ok
  end

  defp inside?(path, dir), do: String.starts_with?(path, dir <> "/")

  # Under `root` with no skipped directory above it: the sandbox, its manifest and its
  # deps mirror (siblings) would be inputs of the next sync.
  defp unskipped_under?(sandbox, root, skip) do
    inside?(sandbox, root) and
      sandbox
      |> Path.relative_to(root)
      |> Path.split()
      |> Enum.drop(-1)
      |> Enum.all?(&(&1 not in skip))
  end

  # Sandbox files with no input: those the manifest names and those found on disk.
  defp stale(old, on_disk, wanted) do
    old
    |> Map.keys()
    |> Enum.concat(on_disk)
    |> Enum.uniq()
    |> Enum.reject(&MapSet.member?(wanted, &1))
    |> Enum.sort()
  end

  # Inputs -------------------------------------------------------------------------------

  defp inputs(root, dirs, files, skip) do
    from_dirs = Enum.flat_map(dirs, &list(root, &1, skip))
    top = Enum.filter(files, &regular?(Path.join(root, &1)))
    Enum.uniq(top ++ from_dirs)
  end

  # The files under the directory `rel` of `root` (`""` for `root` itself).
  defp list(root, rel, skip) do
    case File.ls(Path.join(root, rel)) do
      {:ok, names} ->
        names |> Enum.sort() |> Enum.flat_map(&entry(root, join(rel, &1), &1, skip))

      {:error, _reason} ->
        []
    end
  end

  defp join("", name), do: name
  defp join(rel, name), do: Path.join(rel, name)

  defp entry(root, rel, name, skip) do
    case File.lstat(Path.join(root, rel)) do
      {:ok, %{type: :directory}} -> if name in skip, do: [], else: list(root, rel, skip)
      {:ok, %{type: :regular}} -> [rel]
      {:ok, %{type: :symlink}} -> if regular?(Path.join(root, rel)), do: [rel], else: []
      _other -> []
    end
  end

  defp regular?(path), do: match?({:ok, %{type: :regular}}, File.stat(path))

  # One file -----------------------------------------------------------------------------

  defp sync_one(rel, {root, sandbox, guard, fs}, old, override, written) do
    source = Path.join(root, rel)
    target = Path.join(sandbox, rel)
    stat = stat(source)
    override_hash = override && hash(override)
    # juggernaut:ignore[conditional:true, relational] with no record, unchanged_input?/3 fails
    target_kept? = old != nil and old["target"] == target_stat(target)

    if target_kept? and unchanged_input?(old, stat, override_hash) do
      {{rel, old}, written}
    else
      unlink_dirs(rel, guard, fs)
      content = override || content(rel, source, root)
      entry = Map.merge(%{"hash" => hash(content), "override" => override_hash}, stat)
      # juggernaut:ignore[conditional:false] speed only: the file read gives the same answer
      held? = if target_kept?, do: old["hash"] == entry["hash"], else: holds?(target, content)
      written = if held?, do: written, else: write!(target, content, rel, written, guard)
      :ok = keep_mode(target, stat["mode"], guard)
      # juggernaut:ignore[map_keyword] an entry made here has no "target" yet
      {{rel, Map.put(entry, "target", target_stat(target))}, written}
    end
  end

  # Whether the sandbox file holds `content`, read and compared.
  defp holds?(target, content), do: File.read(target) == {:ok, content}

  defp unchanged_input?(old, stat, override_hash) do
    old["size"] == stat["size"] and old["mtime"] == stat["mtime"] and old["mode"] == stat["mode"] and
      old["override"] == override_hash and (override_hash == nil or old["hash"] == override_hash)
  end

  defp stat(path) do
    case File.stat(path, time: :posix) do
      {:ok, %{size: size, mtime: mtime, mode: mode}} ->
        %{"size" => size, "mtime" => mtime, "mode" => permissions(mode)}

      {:error, _reason} ->
        %{"size" => nil, "mtime" => nil, "mode" => nil}
    end
  end

  defp target_stat(path) do
    case File.stat(path, time: :posix) do
      {:ok, %{size: size, mtime: mtime, mode: mode}} -> [size, mtime, permissions(mode)]
      {:error, _reason} -> nil
    end
  end

  defp permissions(mode), do: Bitwise.band(mode, 0o7777)

  # The sandbox file gets its input's permission bits; an override with no input file
  # keeps the default.
  defp keep_mode(_target, nil, _guard), do: :ok

  defp keep_mode(target, mode, guard) do
    case target_stat(target) do
      [_size, _mtime, ^mode] -> :ok
      _other -> guarded!(FileGuard.chmod(target, mode, guard))
    end
  end

  defp content("mix.exs", source, root), do: source |> File.read!() |> MixExs.rewrite(root)
  defp content(_rel, source, _root), do: File.read!(source)

  # Mix looks at a file again only when its mtime or size differs from what it recorded,
  # so a same-size rewrite within the same second must still move the mtime
  # (docs/dependencies/mix-compile.md). Any different value will do, an earlier one too.
  defp write!(target, content, rel, written, guard) do
    before = mtime(target)

    case Store.write_atomic(target, content, guard) do
      {:error, reason} when is_atom(reason) ->
        raise File.Error, reason: reason, action: "write to", path: target

      written_or_refused ->
        guarded!(written_or_refused)
    end

    # A file that was not there has no mtime to keep apart from (nil never equals one).
    if mtime(target) == before,
      # juggernaut:ignore[arithmetic, integer, operand_swap] any other mtime will do, as above
      do: guarded!(FileGuard.touch(target, before - 1, guard))

    [rel | written]
  end

  # A directory of the sandbox that a test replaced with a symbolic link (to a shared
  # scratch directory, say) is a directory again: the link is removed, never written
  # through, so nothing is written outside the sandbox (HOL-166).
  defp unlink_dirs(rel, guard, fs) do
    rel
    |> Path.dirname()
    |> Path.split()
    # A root file's directory is ".": the sandbox itself, never a link it holds.
    |> Enum.scan(guard[:root], &Path.join(&2, &1))
    |> Enum.each(fn dir ->
      if match?({:ok, %{type: :symlink}}, File.lstat(dir)), do: unlinked!(dir, guard, fs)
    end)
  end

  # Removing the link must work: a directory left a link would be written through.
  defp unlinked!(link, guard, fs) do
    case fs.rm(link, guard) do
      {:error, reason} when is_atom(reason) ->
        raise File.Error, reason: reason, action: "remove the link", path: link

      removed_or_refused ->
        guarded!(removed_or_refused)
    end
  end

  defp mtime(path) do
    case File.stat(path, time: :posix) do
      {:ok, %{mtime: mtime}} -> mtime
      {:error, _reason} -> nil
    end
  end

  # Manifest -----------------------------------------------------------------------------

  defp read_manifest(path) do
    case Store.read_json(path) do
      {:ok, %{"format" => @format, "files" => files}} when is_map(files) -> files
      _missing_or_other -> %{}
    end
  end

  # The manifest is one file beside the sandbox, in its parent directory, which may hold
  # the working directory (a sandbox beside it): the sandbox itself was refused there
  # (`check_cwd/2`), and only this one named file is written in the parent.
  defp write_manifest(path, files, cwd) do
    guard = [root: Path.dirname(path), caller: "the sandbox sync", cwd: cwd, project: true]
    json = Jason.encode!(%{"format" => @format, "files" => files})
    guarded!(Store.write_atomic(path, json, guard))
  end
end
