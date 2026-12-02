defmodule Juggernaut.FileGuard do
  @moduledoc """
  The one way Juggernaut writes, links, renames or deletes files while it runs (HOL-166):
  the sandbox sync and its restores, the store (runs, cache, coverage, lock, history) and
  the sandbox's build. Each operation names the directory it may touch (`root`) and its
  caller, and is refused, with a `sandbox` error naming both, when its target is:

    * empty or relative: a relative path resolves in the working directory, which in a
      mutation worker is the sandbox every worker boots from (HOL-157, HOL-166);
    * outside `root`, or names `..`;
    * reached through a symbolic link under `root` (a directory a test replaced with a
      link would lead the write out of `root`);
    * the working directory or a directory above it.

  `root` itself must be absolute and must not be the working directory or a directory
  above it: a sync or a cleanup rooted there would empty it. `project: true` lifts that
  one rule for a caller that writes named files there: the project's own files (triage
  claims, warm-safe declarations, a report's `--output`) and the sandbox's manifest beside
  it; every rule on the target still holds.

  Writes go to a temporary file renamed into place, so a file is replaced, never
  rewritten in place: a reader that holds the old one (a hard link, an open handle) keeps
  what it had.
  """

  alias Juggernaut.Error

  # `:cwd` replaces the working directory a refusal protects (`cwd/1`); `:mode` is read by
  # `write/3` alone.
  @type opts :: [
          root: Path.t(),
          caller: String.t(),
          project: boolean(),
          cwd: Path.t(),
          mode: non_neg_integer()
        ]

  @doc "`:ok` when `target` may be touched under `opts`, else the refusal."
  @spec check(Path.t(), opts()) :: :ok | {:error, Error.t()}
  def check(target, opts) do
    root = Keyword.fetch!(opts, :root)
    caller = Keyword.fetch!(opts, :caller)

    case refusal(target, root, Keyword.get(opts, :project, false), cwd(opts)) do
      nil -> :ok
      why -> {:error, refused(target, root, caller, why)}
    end
  end

  @doc """
  Writes `contents` to `target` through a temporary file renamed into place, its parent
  directories made as needed. `:mode` sets the permissions before anything is written.
  """
  @spec write(Path.t(), iodata(), keyword()) :: :ok | {:error, Error.t() | File.posix()}
  def write(target, contents, opts) do
    tmp = "#{target}.tmp-#{System.unique_integer([:positive])}"

    with :ok <- check(target, opts),
         :ok <- File.mkdir_p(Path.dirname(target)),
         :ok <- restrict(tmp, opts[:mode]),
         :ok <- File.write(tmp, contents) do
      renamed(File.rename(tmp, target), tmp)
    else
      {:error, %Error{}} = refused ->
        refused

      {:error, _reason} = error ->
        File.rm(tmp)
        error
    end
  end

  defp restrict(_tmp, nil), do: :ok
  defp restrict(tmp, mode), do: with(:ok <- File.write(tmp, ""), do: File.chmod(tmp, mode))

  defp renamed(:ok, _tmp), do: :ok

  defp renamed(error, tmp) do
    File.rm(tmp)
    error
  end

  @doc "Appends `contents` to `target`, its parent directories made as needed."
  @spec append(Path.t(), iodata(), keyword()) :: :ok | {:error, Error.t() | File.posix()}
  def append(target, contents, opts) do
    with :ok <- check(target, opts),
         :ok <- File.mkdir_p(Path.dirname(target)),
         do: File.write(target, contents, [:append])
  end

  @doc "Makes the directory `target` and its parents; `target` may be `root` itself."
  @spec mkdir_p(Path.t(), keyword()) :: :ok | {:error, Error.t() | File.posix()}
  def mkdir_p(target, opts) do
    with :ok <- check_dir(target, opts), do: File.mkdir_p(target)
  end

  @doc "Removes the file `target` (`File.rm/1`)."
  @spec rm(Path.t(), keyword()) :: :ok | {:error, Error.t() | File.posix()}
  def rm(target, opts), do: with(:ok <- check(target, opts), do: File.rm(target))

  @doc "Removes `target` and everything under it (`File.rm_rf/1`)."
  @spec rm_rf(Path.t(), keyword()) ::
          {:ok, [Path.t()]} | {:error, Error.t() | File.posix(), Path.t()}
  def rm_rf(target, opts) do
    case check(target, opts) do
      :ok -> File.rm_rf(target)
      {:error, error} -> {:error, error, target}
    end
  end

  @doc "Renames `from` to `to`, both under `root`."
  @spec rename(Path.t(), Path.t(), keyword()) :: :ok | {:error, Error.t() | File.posix()}
  def rename(from, to, opts) do
    with :ok <- check(from, opts), :ok <- check(to, opts), do: File.rename(from, to)
  end

  @doc "Hard-links `to` to `from`, both under `root` (the checkout lock's claim)."
  @spec ln(Path.t(), Path.t(), keyword()) :: :ok | {:error, Error.t() | File.posix()}
  def ln(from, to, opts) do
    with :ok <- check(from, opts), :ok <- check(to, opts), do: File.ln(from, to)
  end

  @doc "Sets the permission bits of `target`."
  @spec chmod(Path.t(), non_neg_integer(), keyword()) :: :ok | {:error, Error.t() | File.posix()}
  def chmod(target, mode, opts),
    do: with(:ok <- check(target, opts), do: File.chmod(target, mode))

  @doc "Sets the mtime of `target` (POSIX seconds)."
  @spec touch(Path.t(), integer(), keyword()) :: :ok | {:error, Error.t() | File.posix()}
  def touch(target, mtime, opts),
    do: with(:ok <- check(target, opts), do: File.touch(target, mtime))

  # A directory may be the root itself.
  defp check_dir(target, opts) do
    if is_binary(target) and target == opts[:root] and absolute?(target),
      do: check_root(opts),
      else: check(target, opts)
  end

  defp check_root(opts) do
    root = Keyword.fetch!(opts, :root)

    case root_refusal(root, Keyword.get(opts, :project, false), cwd(opts)) do
      nil -> :ok
      why -> {:error, refused(root, root, Keyword.fetch!(opts, :caller), why)}
    end
  end

  # Why `target` may not be touched, or nil.
  defp refusal(target, root, project?, cwd) do
    cond do
      not is_binary(target) or target == "" -> "the target is empty"
      not absolute?(target) -> "the target is a relative path, which resolves in #{cwd}"
      why = root_refusal(root, project?, cwd) -> why
      true -> placement(target, root, cwd)
    end
  end

  # Why `target`, absolute, may not be touched under a sound `root`, or nil.
  defp placement(target, root, cwd) do
    cond do
      not normal?(target) -> "the target names .."
      not inside?(target, root) -> "the target is outside #{root}"
      holds?(target, cwd) -> "the target holds the working directory, #{cwd}"
      link = linked(root, target) -> "the target is reached through the symbolic link #{link}"
      true -> nil
    end
  end

  defp root_refusal(root, project?, cwd) do
    cond do
      not is_binary(root) or root == "" -> "the root is empty"
      not absolute?(root) -> "the root is a relative path, which resolves in #{cwd}"
      not normal?(root) -> "the root names .."
      not project? and holds?(root, cwd) -> "the root holds the working directory, #{cwd}"
      true -> nil
    end
  end

  defp absolute?(path), do: Path.type(path) == :absolute
  defp normal?(path), do: ".." not in Path.split(path)

  # Whether `dir` is `path` or a directory above it, by path segments.
  defp holds?(dir, path) do
    dir = Path.split(dir)
    Enum.take(Path.split(path), length(dir)) == dir
  end

  defp inside?(target, root), do: target != root and holds?(root, target)

  # The first symbolic link among the directories between `root` and `target`, or nil.
  defp linked(root, target) do
    root_parts = Path.split(root)

    target
    |> Path.dirname()
    |> Path.split()
    |> Enum.drop(length(root_parts))
    |> Enum.scan(root, &Path.join(&2, &1))
    |> Enum.find(&match?({:ok, %{type: :symlink}}, File.lstat(&1)))
  end

  # The working directory: `:cwd`, else the one a test set for this process
  # (`put_cwd/1`), else this VM's.
  defp cwd(opts),
    do: Keyword.get_lazy(opts, :cwd, fn -> Process.get({__MODULE__, :cwd}) || File.cwd!() end)

  @doc false
  # For tests: the working directory this process's guarded operations protect, in place
  # of this VM's (which in a mutation worker is the live sandbox), so a test can show what
  # a caller does when its directory holds the working directory, in a scratch one.
  @spec put_cwd(Path.t() | nil) :: Path.t() | nil
  def put_cwd(cwd), do: Process.put({__MODULE__, :cwd}, cwd)

  defp refused(target, root, caller, why) do
    Error.infrastructure(
      "#{caller} refused to touch #{inspect(target)}: #{why}",
      %{category: "sandbox", retry: false, caller: caller, target: target, root: root}
    )
  end
end
