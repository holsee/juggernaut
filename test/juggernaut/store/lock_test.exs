defmodule Juggernaut.Store.LockTest do
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Error
  alias Juggernaut.FakeFileGuard
  alias Juggernaut.FileGuard
  alias Juggernaut.Store.Layout
  alias Juggernaut.Store.Lock

  @moduletag :tmp

  setup %{tmp_dir: dir} do
    {:ok, :created} = Layout.ensure(dir)
    :ok
  end

  # The lock file's last heartbeat, its mtime: whole seconds, so a `now` read from the
  # clock after it can be up to a second later than the age the lock sees (HOL-158).
  defp heartbeat(dir) do
    %{mtime: mtime} = File.stat!(Layout.lock_file(dir), time: :posix)
    DateTime.from_unix!(mtime)
  end

  defp written_at(path), do: DateTime.from_unix!(File.stat!(path, time: :posix).mtime)

  defp opts(extra),
    do: Keyword.merge([os_pid: "100", host: "box", alive?: fn _ -> true end], extra)

  test "acquire writes the holder and release removes it", %{tmp_dir: dir} do
    assert {:ok, lock} = Lock.acquire(dir, "run-1", opts([]))
    assert lock.replaced == nil
    holder = dir |> Layout.lock_file() |> File.read!() |> Jason.decode!()
    assert %{"format" => 1, "run_id" => "run-1", "os_pid" => "100", "host" => "box"} = holder
    assert holder["pid"] == inspect(self())
    assert holder["heartbeat_ms"] == Lock.heartbeat_ms()
    assert {:ok, _, 0} = DateTime.from_iso8601(holder["started_at"])

    assert Lock.release(lock) == :ok
    refute File.exists?(Layout.lock_file(dir))
  end

  describe "release_own/1" do
    test "removes the lock a run of this VM took", %{tmp_dir: dir} do
      assert Lock.release_own(dir) == :ok
      {:ok, lock} = Lock.acquire(dir, "run-1", opts([]))
      assert Lock.release_own(dir) == :ok
      refute File.exists?(lock.path)
    end

    # Two containers with one host name, each running the task as process 1 (review of
    # HOL-596): the other's live lock names our host and our pid.
    test "leaves a live lock with this host and pid that another run took", %{tmp_dir: dir} do
      {:ok, lock} = Lock.acquire(dir, "run-1")
      theirs = lock.path |> File.read!() |> String.replace("run-1", "run-2")
      File.write!(lock.path, theirs)

      assert Lock.release_own(dir) == :ok
      assert File.read!(lock.path) == theirs

      # Nor does a run that was refused the lock make it ours.
      assert {:error, _held} = Lock.acquire(dir, "run-3")
      assert Lock.release_own(dir) == :ok
      assert File.read!(lock.path) == theirs
    end

    test "leaves a lock another process took for a run of the same id", %{tmp_dir: dir} do
      {:ok, lock} = Lock.acquire(dir, "run-1", opts([]))
      theirs = lock.path |> File.read!() |> String.replace(~s("100"), ~s("200"))
      File.write!(lock.path, theirs)
      assert Lock.release_own(dir) == :ok
      assert File.read!(lock.path) == theirs
    end

    test "a lock that was released, or never taken, is no longer this VM's", %{tmp_dir: dir} do
      {:ok, lock} = Lock.acquire(dir, "run-1", opts([]))
      record = File.read!(lock.path)
      assert {:error, _held} = Lock.acquire(dir, "run-2", opts([]))
      :ok = Lock.release(lock)

      for later <- [record, String.replace(record, "run-1", "run-2")] do
        File.write!(lock.path, later)
        assert Lock.release_own(dir) == :ok
        assert File.exists?(lock.path)
      end
    end

    test "a signal finds the lock known from the moment its record is in place", %{
      tmp_dir: dir
    } do
      # The release runs where the signal could: after the link, before acquire returns.
      FakeFileGuard.script(%{
        ln: fn [from, to, guard] ->
          :ok = FileGuard.ln(from, to, guard)
          Lock.release_own(dir)
        end
      })

      assert {:ok, lock} = Lock.acquire(dir, "run-1", opts(file_guard: FakeFileGuard))
      refute File.exists?(lock.path)
    end

    test "leaves a file that is no lock record", %{tmp_dir: dir} do
      File.write!(Layout.lock_file(dir), "garbage")
      assert Lock.release_own(dir) == :ok
      assert File.exists?(Layout.lock_file(dir))
    end
  end

  # HOL-608 review: where no process can be asked (no /proc and no kill, as on Windows),
  # os_pid_alive?/1 says it may be alive, where 0.6.0 raised. A dead holder's lock is then
  # never taken over by itself, so the refusal must say how to take it.
  test "a holder whose pid cannot be asked is refused, naming --force-unlock", %{tmp_dir: dir} do
    {:ok, _} = Lock.acquire(dir, "run-1", opts([]))
    cannot_ask = fn _os_pid -> true end

    assert {:error, %Error{} = error} =
             Lock.acquire(dir, "run-2", opts(os_pid: "200", alive?: cannot_ask))

    assert error.message =~ "run again with --force-unlock (or delete #{Layout.lock_file(dir)})"

    assert {:ok, _} =
             Lock.acquire(dir, "run-2", opts(os_pid: "200", alive?: cannot_ask, force: true))
  end

  test "a lock held by a live process on this host is exit 3 naming the holder", %{tmp_dir: dir} do
    {:ok, _} = Lock.acquire(dir, "run-1", opts([]))

    assert {:error, %Error{type: :infrastructure} = error} =
             Lock.acquire(dir, "run-2", opts(os_pid: "200"))

    holder = error.details.holder

    assert error.message ==
             "checkout lock held by OS pid 100 on box (run run-1, since #{holder["started_at"]}); " <>
               "wait for it to finish; if that run is gone (its container was removed), " <>
               "run again with --force-unlock (or delete #{Layout.lock_file(dir)})"

    assert {error.category, error.retry} == {"lock", true}
    assert holder["run_id"] == "run-1"
    assert error.details == %{lock: Layout.lock_file(dir), holder: holder}
  end

  test "a lock whose process is gone on this host is replaced and reported", %{tmp_dir: dir} do
    {:ok, _} = Lock.acquire(dir, "run-1", opts([]))

    assert {:ok, lock} =
             Lock.acquire(dir, "run-2", opts(os_pid: "200", alive?: &(&1 != "100")))

    assert lock.replaced["run_id"] == "run-1"
    assert (dir |> Layout.lock_file() |> File.read!() |> Jason.decode!())["run_id"] == "run-2"
  end

  test "a lock from another host is held until it goes unrefreshed", %{tmp_dir: dir} do
    {:ok, other} = Lock.acquire(dir, "run-1", opts(host: "container-a"))
    :ok = Lock.refresh(other)

    assert {:error, %Error{}} = Lock.acquire(dir, "run-2", opts(host: "container-b"))

    later = DateTime.add(DateTime.utc_now(), 301, :second)
    assert {:ok, lock} = Lock.acquire(dir, "run-2", opts(host: "container-b", now: later))
    assert lock.replaced["host"] == "container-a"
  end

  test "a lock from another host is taken over once two of its heartbeats are missed", %{
    tmp_dir: dir
  } do
    {:ok, _} = Lock.acquire(dir, "run-1", opts(host: "container-a", heartbeat_ms: 10_000))
    now = heartbeat(dir)

    assert {:error, %Error{} = error} =
             Lock.acquire(dir, "run-2", opts(host: "container-b", now: DateTime.add(now, 18)))

    assert error.message =~ "run again with --force-unlock"

    assert {:ok, lock} =
             Lock.acquire(dir, "run-2", opts(host: "container-b", now: DateTime.add(now, 21)))

    assert Lock.takeover_message(lock) ==
             "took over the checkout lock of run run-1 (OS pid 100 on container-a): its " <>
               "last heartbeat is over 20 s old, twice the 10 s interval it states, so its " <>
               "holder is gone"
  end

  test "a lock record without a heartbeat interval is held for 5 minutes", %{tmp_dir: dir} do
    record = %{"format" => 1, "run_id" => "old", "os_pid" => "7", "host" => "container-a"}
    File.write!(Layout.lock_file(dir), Jason.encode!(record))
    now = heartbeat(dir)

    assert {:error, %Error{}} =
             Lock.acquire(dir, "run-2", opts(host: "b", now: DateTime.add(now, 299)))

    assert {:ok, lock} = Lock.acquire(dir, "run-2", opts(host: "b", now: DateTime.add(now, 301)))
    assert Lock.takeover_message(lock) =~ "its record states no interval"
  end

  test "force removes a lock whose holder is alive and says so", %{tmp_dir: dir} do
    {:ok, _} = Lock.acquire(dir, "run-1", opts(host: "container-a"))

    assert {:ok, lock} = Lock.acquire(dir, "run-2", opts(host: "container-b", force: true))
    assert lock.replaced["run_id"] == "run-1"

    assert Lock.takeover_message(lock) ==
             "removed the checkout lock of run run-1 (OS pid 100 on container-a), " <>
               "as --force-unlock asked"

    assert (dir |> Layout.lock_file() |> File.read!() |> Jason.decode!())["run_id"] == "run-2"
  end

  test "force with no lock, or an unreadable one, takes it", %{tmp_dir: dir} do
    assert {:ok, lock} = Lock.acquire(dir, "run-1", opts(force: true))
    assert lock.replaced == nil and Lock.takeover_message(lock) == nil
    Lock.release(lock)

    File.write!(Layout.lock_file(dir), "garbage")
    assert {:ok, lock} = Lock.acquire(dir, "run-2", opts(force: true))
    assert Lock.takeover_message(lock) =~ "removed an unreadable checkout lock"
  end

  test "a process gone on this host and an unreadable lock say why they were taken", %{
    tmp_dir: dir
  } do
    {:ok, _} = Lock.acquire(dir, "run-1", opts([]))
    {:ok, lock} = Lock.acquire(dir, "run-2", opts(os_pid: "200", alive?: &(&1 != "100")))
    assert Lock.takeover_message(lock) =~ "run run-1 (OS pid 100 on box): that process is gone"
    Lock.release(lock)

    File.write!(Layout.lock_file(dir), "garbage")
    later = DateTime.add(DateTime.utc_now(), 3, :second)
    {:ok, lock} = Lock.acquire(dir, "run-3", opts(now: later))
    assert Lock.takeover_message(lock) =~ "replaced an unreadable checkout lock"
  end

  test "stale_after_ms/1 is twice a stated interval, else 5 minutes" do
    assert Lock.stale_after_ms(%{"heartbeat_ms" => 60_000}) == 120_000
    assert Lock.stale_after_ms(%{"heartbeat_ms" => 0}) == 300_000
    assert Lock.stale_after_ms(%{}) == 300_000
  end

  test "an unreadable lock file is stale once it is old, and is reported", %{tmp_dir: dir} do
    File.write!(Layout.lock_file(dir), "garbage")
    later = DateTime.add(DateTime.utc_now(), 3, :second)

    assert {:ok, %{replaced: %{"unreadable" => true}, run_id: "run-2"}} =
             Lock.acquire(dir, "run-2", opts(now: later))

    assert (dir |> Layout.lock_file() |> File.read!() |> Jason.decode!())["run_id"] == "run-2"
  end

  test "a lock file that is empty or unreadable and fresh is held, not replaced", %{
    tmp_dir: dir
  } do
    path = Layout.lock_file(dir)
    File.write!(path, "")

    # "Now" is the file's own mtime: no wait, on however loaded a host, makes it old (HOL-165).
    assert {:error, %Error{type: :infrastructure} = error} =
             Lock.acquire(dir, "run-2", opts(now: written_at(path)))

    assert error.message ==
             "checkout lock #{path} is unreadable and was modified moments ago, " <>
               "so another run may be taking it; wait for it to finish; if that run is gone " <>
               "(its container was removed), run again with --force-unlock (or delete #{path})"

    assert {error.category, error.retry} == {"lock", true}
    assert error.details == %{lock: path, holder: nil}
    assert File.read!(path) == ""
  end

  test "the lock is never visible without its holder record", %{tmp_dir: dir} do
    {:ok, _} = Lock.acquire(dir, "run-1", opts([]))
    assert File.ls!(dir) |> Enum.sort() == ["LAYOUT", "lock"]
    assert %{"run_id" => "run-1"} = dir |> Layout.lock_file() |> File.read!() |> Jason.decode!()
  end

  test "concurrent acquirers: exactly one takes the lock", %{tmp_dir: dir} do
    results =
      1..20
      |> Task.async_stream(
        fn n -> Lock.acquire(dir, "run-#{n}", opts(os_pid: "#{n}")) end,
        max_concurrency: 20,
        timeout: :infinity
      )
      |> Enum.map(fn {:ok, result} -> result end)

    assert [{:ok, winner}] = Enum.filter(results, &match?({:ok, _}, &1))
    assert Enum.count(results, &match?({:error, %Error{type: :infrastructure}}, &1)) == 19
    holder = dir |> Layout.lock_file() |> File.read!() |> Jason.decode!()
    assert holder["run_id"] == winner.run_id
    assert File.ls!(dir) |> Enum.sort() == ["LAYOUT", "lock"]
  end

  test "concurrent acquirers of a stale lock: exactly one replaces it", %{tmp_dir: dir} do
    {:ok, _} = Lock.acquire(dir, "dead", opts(os_pid: "1"))
    alive? = &(&1 != "1")

    results =
      1..20
      |> Task.async_stream(
        fn n -> Lock.acquire(dir, "run-#{n}", opts(os_pid: "#{n + 1}", alive?: alive?)) end,
        max_concurrency: 20,
        timeout: :infinity
      )
      |> Enum.map(fn {:ok, result} -> result end)

    assert [{:ok, winner}] = Enum.filter(results, &match?({:ok, _}, &1))
    assert winner.replaced["run_id"] == "dead"
    holder = dir |> Layout.lock_file() |> File.read!() |> Jason.decode!()
    assert holder["run_id"] == winner.run_id
    assert File.ls!(dir) |> Enum.sort() == ["LAYOUT", "lock"]
  end

  test "a stale lock replaced by another run meanwhile is put back and held", %{
    tmp_dir: dir
  } do
    {:ok, _} = Lock.acquire(dir, "dead", opts(os_pid: "1"))
    path = Layout.lock_file(dir)

    # Another acquirer swaps the stale lock for its own while this one is judging it.
    race = fn
      "1" ->
        File.rm!(path)
        {:ok, _} = Lock.acquire(dir, "rival", opts(os_pid: "2"))
        false

      _live ->
        true
    end

    assert {:error, %Error{} = error} =
             Lock.acquire(dir, "run-3", opts(os_pid: "3", alive?: race))

    assert error.details.holder["run_id"] == "rival"
    assert (path |> File.read!() |> Jason.decode!())["run_id"] == "rival"
    assert File.ls!(dir) |> Enum.sort() == ["LAYOUT", "lock"]
  end

  test "a stale lock another acquirer is replacing right now is contended", %{tmp_dir: dir} do
    {:ok, _} = Lock.acquire(dir, "dead", opts(os_pid: "1"))
    path = Layout.lock_file(dir)
    stale = File.read!(path)
    marker = Lock.replace_marker(path, stale)
    File.write!(marker, "someone else")

    # "Now" is the marker's own mtime: the rival is replacing the lock right now, however
    # long this host takes to get here (HOL-165).
    assert {:error, %Error{type: :infrastructure} = error} =
             Lock.acquire(
               dir,
               "run-3",
               opts(os_pid: "3", alive?: &(&1 != "1"), now: written_at(marker))
             )

    assert error.message ==
             "checkout lock #{path} is being taken by another run at the same time; " <>
               "wait for it to finish; if that run is gone (its container was removed), " <>
               "run again with --force-unlock (or delete #{path})"

    assert {error.category, error.retry} == {"lock", true}
    assert %{lock: ^path, holder: %{"run_id" => "dead"}} = error.details
    assert map_size(error.details) == 2
    assert File.read!(path) == stale
  end

  test "a replacement marker left by a crashed run is cleared once old", %{tmp_dir: dir} do
    {:ok, _} = Lock.acquire(dir, "dead", opts(os_pid: "1"))
    path = Layout.lock_file(dir)
    File.write!(Lock.replace_marker(path, File.read!(path)), "crashed")
    later = DateTime.add(DateTime.utc_now(), 3, :second)

    assert {:ok, lock} =
             Lock.acquire(dir, "run-3", opts(os_pid: "3", alive?: &(&1 != "1"), now: later))

    assert lock.replaced["run_id"] == "dead"
    assert File.ls!(dir) |> Enum.sort() == ["LAYOUT", "lock"]
  end

  test "a stale lock released meanwhile is taken without reporting a holder", %{tmp_dir: dir} do
    {:ok, _} = Lock.acquire(dir, "dead", opts(os_pid: "1"))
    path = Layout.lock_file(dir)
    gone = fn "1" -> File.rm!(path) == :ok end

    assert {:ok, %{replaced: nil, run_id: "run-3"}} =
             Lock.acquire(dir, "run-3", opts(os_pid: "3", alive?: &(not gone.(&1))))

    assert (path |> File.read!() |> Jason.decode!())["run_id"] == "run-3"
  end

  defp mtime(path), do: File.stat!(path, time: :posix).mtime

  defp age(path) do
    File.touch!(path, System.os_time(:second) - 600)
    mtime(path)
  end

  describe "refresh/1" do
    test "updates the modification time of a lock this holder owns", %{tmp_dir: dir} do
      {:ok, lock} = Lock.acquire(dir, "run-1", opts([]))
      old = age(lock.path)

      assert Lock.refresh(lock) == :ok
      assert mtime(lock.path) > old
      assert (lock.path |> File.read!() |> Jason.decode!())["run_id"] == "run-1"
    end

    test "never creates the lock after it was released or deleted", %{tmp_dir: dir} do
      {:ok, lock} = Lock.acquire(dir, "run-1", opts([]))
      :ok = Lock.release(lock)

      assert Lock.refresh(lock) == :ok
      refute File.exists?(lock.path)
      assert {:ok, %{replaced: nil}} = Lock.acquire(dir, "run-2", opts(os_pid: "200"))
    end

    test "leaves a lock that another run now holds untouched", %{tmp_dir: dir} do
      {:ok, mine} = Lock.acquire(dir, "run-1", opts([]))
      File.rm!(mine.path)
      {:ok, _theirs} = Lock.acquire(dir, "run-2", opts(os_pid: "200"))
      old = age(mine.path)

      assert Lock.refresh(mine) == :ok
      assert mtime(mine.path) == old
      assert (mine.path |> File.read!() |> Jason.decode!())["run_id"] == "run-2"
    end
  end

  test "release leaves a lock that someone else now holds", %{tmp_dir: dir} do
    {:ok, mine} = Lock.acquire(dir, "run-1", opts([]))
    File.rm!(Layout.lock_file(dir))
    {:ok, _theirs} = Lock.acquire(dir, "run-2", opts(os_pid: "200"))

    assert Lock.release(mine) == :ok
    assert (dir |> Layout.lock_file() |> File.read!() |> Jason.decode!())["run_id"] == "run-2"
  end

  test "a store that Layout.ensure/1 has not prepared is refused, untouched", %{tmp_dir: dir} do
    root = Path.join(dir, "unprepared")
    File.mkdir_p!(root)
    assert {:error, %Error{type: :infrastructure} = error} = Lock.acquire(root, "run-1", opts([]))
    assert error.message =~ "is not a store of layout 1"
    assert File.ls!(root) == []
  end

  test "os_pid_alive?/1 knows this VM's OS process" do
    assert Lock.os_pid_alive?(System.pid())
    refute Lock.os_pid_alive?("999999999")
  end

  test "defaults use this OS process and host", %{tmp_dir: dir} do
    assert {:ok, lock} = Lock.acquire(dir, "run-1")
    assert lock.os_pid == System.pid()
    assert is_binary(lock.host) and lock.host != ""
    assert {:error, _} = Lock.acquire(dir, "run-2")
  end

  test "a lock path that cannot be read is a filesystem error, not a held lock", %{tmp_dir: dir} do
    path = Layout.lock_file(dir)
    File.mkdir_p!(path)

    assert {:error, %Error{type: :infrastructure} = error} = Lock.acquire(dir, "run-1", opts([]))
    assert error.message == "cannot read #{path}: illegal operation on a directory"
    assert {error.category, error.retry, error.details} == {"filesystem", false, %{}}
  end

  describe "through the file guard (HOL-166)" do
    test "a refused write is a sandbox error naming the lock, and nothing is taken",
         %{tmp_dir: dir} do
      # A store reached through "..": the guard refuses every lock file there.
      File.mkdir_p!(Path.join(dir, "elsewhere"))
      root = Path.join([dir, "elsewhere", ".."])

      assert {:error, %Error{category: "sandbox", details: details}} =
               Lock.acquire(root, "run-1", opts([]))

      assert details.caller == "the checkout lock"
      assert File.ls!(dir) |> Enum.sort() == ["LAYOUT", "elsewhere"]
    end

    test "a lock that cannot be linked into place says so", %{tmp_dir: dir} do
      FakeFileGuard.script(%{ln: {:error, :eacces}})
      path = Layout.lock_file(dir)

      assert {:error, %Error{message: message, category: "filesystem"}} =
               Lock.acquire(dir, "run-1", opts(file_guard: FakeFileGuard))

      assert message == "cannot create #{path}: permission denied"
      assert [{:write, [_, _, guard]} | _] = FakeFileGuard.calls()
      assert guard == [root: dir, caller: "the checkout lock"]
    end

    test "a stale lock whose marker or rename fails says which", %{tmp_dir: dir} do
      {:ok, _} = Lock.acquire(dir, "dead", opts(os_pid: "1"))
      path = Layout.lock_file(dir)
      marker = Lock.replace_marker(path, File.read!(path))
      dead = opts(os_pid: "3", alive?: &(&1 != "1"), file_guard: FakeFileGuard)

      FakeFileGuard.script(%{
        ln: fn [from, to, guard] ->
          if to == marker, do: {:error, :eacces}, else: FileGuard.ln(from, to, guard)
        end
      })

      assert {:error, %Error{message: message}} = Lock.acquire(dir, "run-3", dead)
      assert message == "cannot create #{marker}: permission denied"

      FakeFileGuard.script(%{rename: {:error, :eacces}})
      assert {:error, %Error{message: message}} = Lock.acquire(dir, "run-3", dead)
      assert message == "cannot replace #{path}: permission denied"
      refute File.exists?(marker)
    end

    test "an old marker that cannot be cleared is tried three times, then contended",
         %{tmp_dir: dir} do
      {:ok, _} = Lock.acquire(dir, "dead", opts(os_pid: "1"))
      path = Layout.lock_file(dir)
      marker = Lock.replace_marker(path, File.read!(path))
      File.write!(marker, "crashed")
      later = DateTime.add(written_at(marker), 3, :second)

      FakeFileGuard.script(%{
        rm: fn [target, guard] ->
          if target == marker, do: {:error, :eacces}, else: FileGuard.rm(target, guard)
        end
      })

      assert {:error, %Error{message: message}} =
               Lock.acquire(
                 dir,
                 "run-3",
                 opts(os_pid: "3", alive?: &(&1 != "1"), now: later, file_guard: FakeFileGuard)
               )

      assert message =~ "is being taken by another run at the same time"
      assert Enum.count(FakeFileGuard.calls(), &match?({:ln, [_, ^marker, _]}, &1)) == 3
    end
  end
end
