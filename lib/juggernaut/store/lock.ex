defmodule Juggernaut.Store.Lock do
  @moduledoc """
  The checkout lock, `_build/juggernaut/lock` (design notes §7.1): one mutation run per
  checkout.

  The lock holds `{"format", "run_id", "pid", "os_pid", "host", "started_at",
  "heartbeat_ms"}`: the holder's host name and the interval at which it refreshes the
  file's modification time (its heartbeat, `heartbeat_ms/0`). It is
  never visible half-written: the record is written to a temporary file, which is then
  hard-linked to `lock`. Linking fails when `lock` exists, so of two concurrent acquirers
  exactly one creates it. A held lock is an infrastructure error (exit 3) naming the
  holder. A file system without hard links is an infrastructure error too.

  A lock is stale, and is replaced, when:

    * it was taken on this host and its OS process is gone; or
    * it was taken on another host (for example another `bin/dev` container, whose
      process ids this one cannot see) and its last heartbeat is older than twice the
      interval its record states (one missed beat is tolerated: a slow file system, a
      busy scheduler); a record without one, from an older Juggernaut, after 5 minutes.
      A holder calls `refresh/1` every `heartbeat_ms/0`, so a live holder never looks
      gone; or
    * it cannot be read as a lock record and was last modified at least
      `unreadable_after_ms` ago (default 2 seconds), so a lock still being written by
      another tool is not mistaken for an abandoned one.

  Replacing a stale lock is a compare-and-swap. The acquirer first claims the replacement
  of that exact stale record by hard-linking its own record to `lock.replace-<hash of the
  stale record>`; of several acquirers that judged the same record stale, only one
  succeeds. The winner checks that `lock` still holds the stale record and renames its
  own record over it; the others try again and find the new holder. A replacement claim
  left behind by a run that crashed is cleared once it is `unreadable_after_ms` old.

  Whenever a lock is taken over, `replaced` carries a `"takeover"` message saying whose
  lock it was and why its holder is known to be gone, for the caller to show. With
  `force: true` (`--force-unlock`) any lock is removed first, whoever holds it: for a
  holder the rules above cannot prove gone, such as a container removed with
  `docker rm -f` less than two heartbeats ago.
  """

  alias Juggernaut.Error
  alias Juggernaut.FileGuard
  alias Juggernaut.Store.Layout

  @format 1
  @heartbeat_ms 60_000
  @legacy_stale_after_ms 5 * 60 * 1000
  @unreadable_after_ms 2_000
  @attempts 3

  @type t :: %{
          path: Path.t(),
          run_id: String.t(),
          os_pid: String.t(),
          host: String.t(),
          replaced: map() | nil
        }

  @doc "How often a holder refreshes the lock (its heartbeat), in milliseconds."
  @spec heartbeat_ms() :: pos_integer()
  def heartbeat_ms, do: @heartbeat_ms

  @doc """
  Takes the lock for `run_id`. Options: `:force` (remove any existing lock first, see the
  module doc); for tests `:os_pid`, `:host`, `:alive?` (`fn os_pid -> boolean end`),
  `:now` (a `DateTime`), `:heartbeat_ms` (the interval this holder states),
  `:unreadable_after_ms`, `:file_guard` (the module whose write, link, rename and removal
  the acquire uses, `Juggernaut.FileGuard` by default).

  Returns the lock; `replaced` holds the stale holder that was replaced (or
  `%{"unreadable" => true}` for an unreadable lock file), so the caller can warn about it.
  `root` must be a prepared store (`Layout.check/1`).
  """
  @spec acquire(Path.t(), String.t(), keyword()) :: {:ok, t()} | {:error, Error.t()}
  def acquire(root, run_id, opts \\ []) do
    path = Layout.lock_file(root)
    me = identity(opts)
    # juggernaut:ignore[list:empty] a negative integer names a temporary file as uniquely
    tmp = "#{path}.new-#{System.unique_integer([:positive])}"

    with :ok <- Layout.check(root),
         :ok <- write_record(tmp, run_id, me, opts),
         {:ok, forced} <- force(path, Keyword.get(opts, :force, false)) do
      # Before the record can be at `path`, so a signal at any moment finds it known.
      :persistent_term.put(taken_key(path, run_id), me)

      try do
        claim(%{path: path, tmp: tmp, run_id: run_id, me: me, opts: opts}, forced, @attempts)
      after
        fs(opts).rm(tmp, guard(tmp))
      end
      |> forget_failed(path, run_id)
    end
  end

  # What `release_own/1` goes by: the runs of this VM that hold a lock, or are taking it.
  defp taken_key(path, run_id), do: {__MODULE__, path, run_id}

  defp forget(path, run_id), do: :persistent_term.erase(taken_key(path, run_id))

  defp forget_failed({:ok, _lock} = taken, _path, _run_id), do: taken

  defp forget_failed({:error, _error} = failed, path, run_id) do
    forget(path, run_id)
    failed
  end

  # `--force-unlock`: whatever holds the lock, it is removed and reported as replaced.
  defp force(_path, false), do: {:ok, nil}

  defp force(path, true) do
    case File.read(path) do
      {:ok, bytes} ->
        FileGuard.rm(path, guard(path))
        holder = decode(bytes) || %{"unreadable" => true}
        {:ok, Map.put(holder, "takeover", forced_message(holder))}

      {:error, _none} ->
        {:ok, nil}
    end
  end

  defp forced_message(%{"unreadable" => true}),
    do: "removed an unreadable checkout lock, as --force-unlock asked"

  defp forced_message(holder),
    do: "removed the checkout lock of #{describe(holder)}, as --force-unlock asked"

  defp describe(holder),
    do: "run #{holder["run_id"]} (OS pid #{holder["os_pid"]} on #{holder["host"]})"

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

  defp write_record(tmp, run_id, me, opts) do
    case fs(opts).write(tmp, contents(run_id, me, opts), guard(tmp)) do
      :ok -> :ok
      {:error, reason} -> {:error, infrastructure("cannot write #{tmp}", reason)}
    end
  end

  defp contents(run_id, me, opts) do
    Jason.encode!(%{
      "format" => @format,
      "run_id" => run_id,
      "pid" => inspect(self()),
      "os_pid" => me.os_pid,
      "host" => me.host,
      "started_at" => opts |> now() |> DateTime.to_iso8601(),
      "heartbeat_ms" => Keyword.get(opts, :heartbeat_ms, @heartbeat_ms)
    })
  end

  defp now(opts), do: Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)

  # Publishes the record; when a lock exists, judges it and, if stale, swaps it out and
  # tries again. Each retry follows a lock that changed under us, so retries are bounded.
  defp claim(req, _replaced, 0), do: contended(req.path)

  defp claim(req, replaced, attempts) do
    case publish(req) do
      :ok -> {:ok, lock(req, replaced)}
      :exists -> judge(req, File.read(req.path), attempts)
      {:error, _} = error -> error
    end
  end

  defp publish(%{tmp: tmp, path: path} = req) do
    case fs(req.opts).ln(tmp, path, guard(path)) do
      :ok -> :ok
      {:error, :eexist} -> :exists
      {:error, reason} -> {:error, infrastructure("cannot create #{path}", reason)}
    end
  end

  # The lock went away between the link and the read: try again.
  defp judge(req, {:error, :enoent}, attempts), do: claim(req, nil, attempts - 1)

  defp judge(req, {:error, reason}, _attempts),
    do: {:error, infrastructure("cannot read #{req.path}", reason)}

  defp judge(req, {:ok, bytes}, attempts) do
    holder = decode(bytes)

    case gone(holder, req.path, req.me, req.opts) do
      nil -> held(holder, req.path)
      why -> replace(req, bytes, takeover(holder, why), attempts)
    end
  end

  defp takeover(nil, why), do: %{"unreadable" => true, "takeover" => why}
  defp takeover(holder, why), do: Map.put(holder, "takeover", why)

  # Only the acquirer that links the marker for this stale record may replace it.
  defp replace(req, bytes, holder, attempts) do
    marker = replace_marker(req.path, bytes)

    case fs(req.opts).ln(req.tmp, marker, guard(marker)) do
      :ok ->
        try do
          swap_in(req, File.read(req.path), bytes, holder, attempts)
        after
          fs(req.opts).rm(marker, guard(marker))
        end

      {:error, :eexist} ->
        marker_taken(req, marker, attempts)

      {:error, reason} ->
        {:error, infrastructure("cannot create #{marker}", reason)}
    end
  end

  @doc false
  # The replacement marker for the stale lock record `bytes`.
  @spec replace_marker(Path.t(), binary()) :: Path.t()
  def replace_marker(path, bytes) do
    hash = :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower) |> binary_part(0, 16)
    "#{path}.replace-#{hash}"
  end

  # Still the stale record: put ours in its place. Changed or gone: judge again.
  defp swap_in(req, {:ok, bytes}, bytes, replaced, _attempts) do
    case fs(req.opts).rename(req.tmp, req.path, guard(req.path)) do
      :ok -> {:ok, lock(req, replaced)}
      {:error, reason} -> {:error, infrastructure("cannot replace #{req.path}", reason)}
    end
  end

  defp swap_in(req, _current, _bytes, _replaced, attempts), do: claim(req, nil, attempts - 1)

  # Another acquirer is replacing the same stale record, or crashed while doing so.
  defp marker_taken(req, marker, attempts) do
    if older_than?(marker, unreadable_after_ms(req.opts), req.opts) do
      fs(req.opts).rm(marker, guard(marker))
      claim(req, nil, attempts - 1)
    else
      contended(req.path)
    end
  end

  defp lock(req, replaced) do
    %{
      path: req.path,
      run_id: req.run_id,
      os_pid: req.me.os_pid,
      host: req.me.host,
      replaced: replaced
    }
  end

  defp holder(path) do
    case File.read(path) do
      {:ok, bytes} -> decode(bytes)
      {:error, _} -> nil
    end
  end

  defp decode(bytes) do
    case Jason.decode(bytes) do
      {:ok, %{"os_pid" => _, "host" => _} = map} -> map
      _ -> nil
    end
  end

  # Why the holder is known to be gone, or nil when it may still be running.
  defp gone(nil, path, _me, opts) do
    if older_than?(path, unreadable_after_ms(opts), opts),
      do: "replaced an unreadable checkout lock left by a run that is gone"
  end

  defp gone(%{"host" => host, "os_pid" => os_pid} = holder, _path, %{host: host}, opts) do
    alive? = Keyword.get(opts, :alive?, &os_pid_alive?/1)

    unless alive?.(os_pid),
      do: "took over the checkout lock of #{describe(holder)}: that process is gone"
  end

  defp gone(holder, path, _me, opts) do
    after_ms = stale_after_ms(holder)

    if older_than?(path, after_ms, opts),
      do:
        "took over the checkout lock of #{describe(holder)}: its last heartbeat is " <>
          "over #{div(after_ms, 1000)} s old, #{beats(holder)}, so its holder is gone"
  end

  @doc false
  # How long a holder on another host may go without a heartbeat before it counts as gone.
  @spec stale_after_ms(map()) :: pos_integer()
  def stale_after_ms(%{"heartbeat_ms" => ms}) when is_integer(ms) and ms > 0, do: 2 * ms
  def stale_after_ms(_legacy), do: @legacy_stale_after_ms

  defp beats(%{"heartbeat_ms" => ms}) when is_integer(ms) and ms > 0,
    do: "twice the #{div(ms, 1000)} s interval it states"

  defp beats(_legacy), do: "and its record states no interval"

  defp unreadable_after_ms(opts),
    do: Keyword.get(opts, :unreadable_after_ms, @unreadable_after_ms)

  defp older_than?(path, after_ms, opts) do
    case File.stat(path, time: :posix) do
      {:ok, %{mtime: mtime}} -> (DateTime.to_unix(now(opts)) - mtime) * 1000 >= after_ms
      {:error, _} -> true
    end
  end

  defp held(nil, path) do
    {:error,
     Error.infrastructure(
       "checkout lock #{path} is unreadable and was modified moments ago, " <>
         "so another run may be taking it; " <> retry_hint(path),
       %{category: "lock", retry: true, lock: path, holder: nil}
     )}
  end

  defp held(holder, path) do
    {:error,
     Error.infrastructure(
       "checkout lock held by OS pid #{holder["os_pid"]} on #{holder["host"]} " <>
         "(run #{holder["run_id"]}, since #{holder["started_at"]}); " <> retry_hint(path),
       %{category: "lock", retry: true, lock: path, holder: holder}
     )}
  end

  defp contended(path) do
    {:error,
     Error.infrastructure(
       "checkout lock #{path} is being taken by another run at the same time; " <>
         retry_hint(path),
       %{category: "lock", retry: true, lock: path, holder: holder(path)}
     )}
  end

  defp retry_hint(path),
    do:
      "wait for it to finish; if that run is gone (its container was removed), " <>
        "run again with --force-unlock (or delete #{path})"

  @doc """
  The message to show for a lock that `acquire/3` took over (`lock.replaced`), or nil
  when none was.
  """
  @spec takeover_message(t()) :: String.t() | nil
  def takeover_message(%{replaced: %{"takeover" => message}}), do: message
  def takeover_message(_lock), do: nil

  defp fs(opts), do: Keyword.get(opts, :file_guard, FileGuard)

  # Every lock file sits in the store root, beside the lock.
  defp guard(path), do: [root: Path.dirname(path), caller: "the checkout lock"]

  defp infrastructure(_what, %Error{} = refused), do: refused

  defp infrastructure(what, reason),
    do:
      Error.infrastructure("#{what}: #{:file.format_error(reason)}", %{
        category: "filesystem",
        retry: false
      })

  @doc "Whether an OS process with this pid exists on this host."
  @spec os_pid_alive?(String.t()) :: boolean()
  def os_pid_alive?(os_pid) do
    kill = System.find_executable("kill")

    cond do
      File.dir?("/proc/self") -> File.dir?("/proc/#{os_pid}")
      kill -> match?({_, 0}, System.cmd(kill, ["-0", os_pid], stderr_to_stdout: true))
      # Nothing to ask with (Windows), so it may be alive.
      true -> true
    end
  end

  @doc """
  Marks the lock as still in use (updates its modification time) if this holder still
  owns it. A lock that is gone or that another run now holds is left alone: `refresh/1`
  never creates the file, so a refresh timer that races `release/1` cannot leave an
  empty lock behind, nor keep another run's lock looking fresh.
  """
  @spec refresh(t()) :: :ok
  def refresh(%{path: path} = lock) do
    if_mine(lock, fn -> :file.change_time(path, :calendar.local_time()) end)
  end

  @doc "Releases the lock if this holder still owns it; otherwise leaves it alone."
  @spec release(t()) :: :ok
  def release(lock), do: remove(lock)

  defp remove(%{path: path, run_id: run_id} = holder) do
    if_mine(holder, fn -> FileGuard.rm(path, guard(path)) end)
    forget(path, run_id)
    :ok
  end

  @doc """
  Releases the lock under `root` if a run of this VM took it (`acquire/3`): for a VM about
  to halt, which has the store but not the lock (`Juggernaut.CLI.Stop`). The run id must be
  one this VM took the lock for: two containers can share a host name and an OS pid.
  """
  @spec release_own(Path.t()) :: :ok
  def release_own(root) do
    path = Layout.lock_file(root)

    with %{"run_id" => run_id} <- holder(path),
         %{} = me <- :persistent_term.get(taken_key(path, run_id), nil) do
      remove(Map.merge(me, %{path: path, run_id: run_id}))
    else
      _not_ours -> :ok
    end
  end

  @doc "The run id of the record at `root`'s lock, or `nil` when there is none to read."
  @spec holder_run(Path.t()) :: String.t() | nil
  def holder_run(root) do
    case holder(Layout.lock_file(root)) do
      %{"run_id" => run_id} -> run_id
      _none -> nil
    end
  end

  @doc """
  Whether `run_id` may still hold the lock under `root`, by the rules of the module doc.
  `true` also when nothing can tell: another host's holder whose heartbeat is not old yet,
  or a lock that cannot be read. Nothing is taken or removed. Options: `:host`, `:alive?`,
  `:now` (`acquire/3`).
  """
  @spec held?(Path.t(), String.t(), keyword()) :: boolean()
  def held?(root, run_id, opts \\ []) do
    path = Layout.lock_file(root)

    case File.read(path) do
      {:ok, bytes} -> holds?(decode(bytes), run_id, path, opts)
      {:error, reason} -> reason != :enoent
    end
  end

  defp holds?(nil, _run_id, _path, _opts), do: true

  defp holds?(%{"run_id" => run_id} = holder, run_id, path, opts),
    do: is_nil(gone(holder, path, identity(opts), opts))

  defp holds?(_another, _run_id, _path, _opts), do: false

  # Runs `fun` only when the lock file holds this holder's record; always `:ok`.
  defp if_mine(%{path: path} = lock, fun) do
    with {:ok, bytes} <- File.read(path),
         true <- mine?(decode(bytes), lock) do
      fun.()
    end

    :ok
  end

  defp mine?(%{"run_id" => run_id, "os_pid" => os_pid, "host" => host}, lock),
    do: run_id == lock.run_id and os_pid == lock.os_pid and host == lock.host

  defp mine?(_other, _lock), do: false
end
