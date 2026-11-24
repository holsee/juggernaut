defmodule Juggernaut.Store.LockTest do
  use ExUnit.Case, async: true

  alias Juggernaut.Error
  alias Juggernaut.Store.Layout
  alias Juggernaut.Store.Lock

  @moduletag tmp_dir: Juggernaut.TestPaths.tmp_dir_tag()

  setup %{tmp_dir: dir} do
    {:ok, :created} = Layout.ensure(dir)
    :ok
  end

  defp opts(extra),
    do: Keyword.merge([os_pid: "100", host: "box", alive?: fn _ -> true end], extra)

  test "acquire writes the holder and release removes it", %{tmp_dir: dir} do
    assert {:ok, lock} = Lock.acquire(dir, "run-1", opts([]))
    assert lock.replaced == nil
    holder = dir |> Layout.lock_file() |> File.read!() |> Jason.decode!()
    assert %{"format" => 1, "run_id" => "run-1", "os_pid" => "100", "host" => "box"} = holder
    assert holder["pid"] == inspect(self())
    assert {:ok, _, 0} = DateTime.from_iso8601(holder["started_at"])

    assert Lock.release(lock) == :ok
    refute File.exists?(Layout.lock_file(dir))
  end

  test "a lock held by a live process on this host is exit 3 naming the holder", %{tmp_dir: dir} do
    {:ok, _} = Lock.acquire(dir, "run-1", opts([]))

    assert {:error, %Error{type: :infrastructure} = error} =
             Lock.acquire(dir, "run-2", opts(os_pid: "200"))

    assert error.message =~ "checkout lock held by OS pid 100 on box (run run-1"
    assert error.details.holder["run_id"] == "run-1"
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

    assert {:error, %Error{type: :infrastructure} = error} =
             Lock.acquire(dir, "run-2", opts([]))

    assert error.message =~ "checkout lock #{path} is unreadable and was modified moments ago"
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
    File.write!(Lock.replace_marker(path, stale), "someone else")

    assert {:error, %Error{type: :infrastructure} = error} =
             Lock.acquire(dir, "run-3", opts(os_pid: "3", alive?: &(&1 != "1")))

    assert error.message =~ "is being taken by another run at the same time"
    assert error.details.holder["run_id"] == "dead"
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
end
