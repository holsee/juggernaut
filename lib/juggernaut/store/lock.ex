defmodule Juggernaut.Store.Lock do
  @moduledoc """
  The checkout lock, `_build/juggernaut/lock` (`DESIGN.md` §7.1): one mutation run per
  checkout.

  The lock is created with `File.open(path, [:write, :exclusive])` and holds
  `{"format", "run_id", "pid", "os_pid", "host", "started_at"}`. A held lock is an
  infrastructure error (exit 3) naming the holder.

  A lock is stale, and is replaced, when:

    * it was taken on this host and its OS process is gone; or
    * it was taken on another host (for example another `bin/dev` container, whose
      process ids this one cannot see) and has not been refreshed for `stale_after_ms`
      (default 5 minutes). A holder that runs longer calls `refresh/1` periodically.

  An unreadable lock file is stale.
  """

  alias Juggernaut.Error
  alias Juggernaut.Store.Layout

  @format 1
  @stale_after_ms 5 * 60 * 1000

  @type t :: %{
          path: Path.t(),
          run_id: String.t(),
          os_pid: String.t(),
          host: String.t(),
          replaced: map() | nil
        }

  @doc """
  Takes the lock for `run_id`. Options (for tests): `:os_pid`, `:host`, `:alive?`
  (`fn os_pid -> boolean end`), `:now` (a `DateTime`), `:stale_after_ms`.

  Returns the lock; `replaced` holds the stale holder that was replaced, so the caller
  can warn about it.
  """
  @spec acquire(Path.t(), String.t(), keyword()) :: {:ok, t()} | {:error, Error.t()}
  def acquire(root, run_id, opts \\ []) do
    path = Layout.lock_file(root)
    me = identity(opts)

    with :ok <- ensure_dir(path) do
      case create(path, run_id, me, opts) do
        :ok -> {:ok, lock(path, run_id, me, nil)}
        :exists -> take_over(path, run_id, me, opts)
        {:error, _} = error -> error
      end
    end
  end

  defp ensure_dir(path) do
    dir = Path.dirname(path)

    case File.mkdir_p(dir) do
      :ok ->
        :ok

      {:error, reason} ->
        {:error, Error.infrastructure("cannot create #{dir}: #{:file.format_error(reason)}")}
    end
  end

  defp identity(opts) do
    %{
      os_pid: Keyword.get_lazy(opts, :os_pid, &System.pid/0),
      host: Keyword.get_lazy(opts, :host, &hostname/0)
    }
  end

  defp hostname do
    {:ok, name} = :inet.gethostname()
    List.to_string(name)
  end

  defp lock(path, run_id, me, replaced),
    do: %{path: path, run_id: run_id, os_pid: me.os_pid, host: me.host, replaced: replaced}

  defp create(path, run_id, me, opts) do
    case File.open(path, [:write, :exclusive]) do
      {:ok, io} ->
        IO.binwrite(io, contents(run_id, me, opts))
        File.close(io)

      {:error, :eexist} ->
        :exists

      {:error, reason} ->
        {:error, Error.infrastructure("cannot create #{path}: #{:file.format_error(reason)}")}
    end
  end

  defp contents(run_id, me, opts) do
    Jason.encode!(%{
      "format" => @format,
      "run_id" => run_id,
      "pid" => inspect(self()),
      "os_pid" => me.os_pid,
      "host" => me.host,
      "started_at" => opts |> now() |> DateTime.to_iso8601()
    })
  end

  defp now(opts), do: Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)

  defp take_over(path, run_id, me, opts) do
    holder = holder(path)

    if stale?(holder, path, me, opts) do
      File.rm(path)

      case create(path, run_id, me, opts) do
        :ok -> {:ok, lock(path, run_id, me, holder)}
        :exists -> held(holder(path), path)
        {:error, _} = error -> error
      end
    else
      held(holder, path)
    end
  end

  defp holder(path) do
    with {:ok, contents} <- File.read(path),
         {:ok, %{"os_pid" => _, "host" => _} = map} <- Jason.decode(contents) do
      map
    else
      _ -> nil
    end
  end

  defp stale?(nil, _path, _me, _opts), do: true

  defp stale?(%{"host" => host, "os_pid" => os_pid}, _path, %{host: host}, opts) do
    alive? = Keyword.get(opts, :alive?, &os_pid_alive?/1)
    not alive?.(os_pid)
  end

  defp stale?(_foreign, path, _me, opts) do
    after_ms = Keyword.get(opts, :stale_after_ms, @stale_after_ms)

    case File.stat(path, time: :posix) do
      {:ok, %{mtime: mtime}} -> DateTime.to_unix(now(opts)) - mtime > div(after_ms, 1000)
      {:error, _} -> true
    end
  end

  defp held(holder, path) do
    holder = holder || %{}

    {:error,
     Error.infrastructure(
       "checkout lock held by OS pid #{holder["os_pid"]} on #{holder["host"]} " <>
         "(run #{holder["run_id"]}, since #{holder["started_at"]}); " <>
         "wait for it to finish, or delete #{path} if no run is active",
       %{lock: path, holder: holder}
     )}
  end

  @doc "Whether an OS process with this pid exists on this host."
  @spec os_pid_alive?(String.t()) :: boolean()
  def os_pid_alive?(os_pid) do
    if File.dir?("/proc/self"),
      do: File.dir?("/proc/#{os_pid}"),
      else: match?({_, 0}, System.cmd("kill", ["-0", os_pid], stderr_to_stdout: true))
  end

  @doc "Marks the lock as still in use (updates its modification time)."
  @spec refresh(t()) :: :ok | {:error, File.posix()}
  def refresh(%{path: path}), do: File.touch(path)

  @doc "Releases the lock if this holder still owns it; otherwise leaves it alone."
  @spec release(t()) :: :ok
  def release(%{path: path} = lock) do
    case holder(path) do
      %{"run_id" => run_id, "os_pid" => os_pid, "host" => host}
      when run_id == lock.run_id and os_pid == lock.os_pid and host == lock.host ->
        File.rm(path)
        :ok

      _other ->
        :ok
    end
  end
end
