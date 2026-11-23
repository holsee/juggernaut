defmodule Juggernaut.Store.LockTest do
  use ExUnit.Case, async: true

  alias Juggernaut.Error
  alias Juggernaut.Store.Layout
  alias Juggernaut.Store.Lock

  @moduletag :tmp_dir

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

  test "an unreadable lock file is stale", %{tmp_dir: dir} do
    File.mkdir_p!(dir)
    File.write!(Layout.lock_file(dir), "garbage")
    assert {:ok, %{replaced: nil, run_id: "run-2"}} = Lock.acquire(dir, "run-2", opts([]))
  end

  test "release leaves a lock that someone else now holds", %{tmp_dir: dir} do
    {:ok, mine} = Lock.acquire(dir, "run-1", opts([]))
    File.rm!(Layout.lock_file(dir))
    {:ok, _theirs} = Lock.acquire(dir, "run-2", opts(os_pid: "200"))

    assert Lock.release(mine) == :ok
    assert (dir |> Layout.lock_file() |> File.read!() |> Jason.decode!())["run_id"] == "run-2"
  end

  test "a lock path that cannot be created is an infrastructure error", %{tmp_dir: dir} do
    File.write!(Path.join(dir, "afile"), "")
    root = Path.join([dir, "afile", "store"])
    assert {:error, %Error{type: :infrastructure} = error} = Lock.acquire(root, "run-1", opts([]))
    assert error.message =~ "cannot create"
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
