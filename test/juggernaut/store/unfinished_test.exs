defmodule Juggernaut.Store.UnfinishedTest do
  @moduledoc """
  The mark a run leaves until it is recorded (HOL-608): what is left of it however the run
  ends, and what `latest/2` says of a run that left one.
  """
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Error
  alias Juggernaut.Fixtures
  alias Juggernaut.Store.Layout
  alias Juggernaut.Store.Lock
  alias Juggernaut.Store.Runs
  alias Juggernaut.Store.Unfinished

  @moduletag :tmp

  # The fixture run is recorded; these start after it.
  @recorded "20261123T150102Z-7f3a"
  @next "20261124T090000Z-0b0b"
  @last "20261125T090000Z-0c0c"

  setup %{tmp_dir: dir} do
    {:ok, :created} = Layout.ensure(dir)
    :ok = Runs.write(dir, Fixtures.run())
    :ok
  end

  defp marks(dir), do: dir |> Layout.runs_dir() |> Path.join("*.started") |> Path.wildcard()

  # A run that is killed: it starts and never comes back.
  defp killed(dir, id) do
    {pid, ref} = spawn_monitor(fn -> Unfinished.track(dir, id, fn -> exit_now() end) end)
    # The run writes its mark first: on a busy machine that can take longer than 100 ms.
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 5_000
  end

  defp exit_now do
    Process.exit(self(), :kill)
    Process.sleep(:infinity)
  end

  defp recorded(dir, id), do: :ok = Runs.write(dir, Fixtures.run(id: id))

  describe "track/3" do
    test "marks the run while it runs, and returns what it returns", %{tmp_dir: dir} do
      assert Unfinished.track(dir, @next, fn ->
               assert marks(dir) == [Layout.started_file(dir, @next)]
               assert %{run_id: @next} = Unfinished.latest(dir)
               recorded(dir, @next)
               {:ok, :run}
             end) == {:ok, :run}

      assert marks(dir) == []
      assert Unfinished.latest(dir) == nil
    end

    test "a recorded run takes the marks of the runs before it away", %{tmp_dir: dir} do
      killed(dir, @next)

      Unfinished.track(dir, @last, fn ->
        recorded(dir, @last)
        {:error, Error.infrastructure("the pool died", %{category: "pool", retry: true})}
      end)

      assert marks(dir) == []
    end

    test "a recorded run leaves the mark of a run that started after it", %{tmp_dir: dir} do
      killed(dir, @last)
      Unfinished.track(dir, @next, fn -> recorded(dir, @next) end)
      assert marks(dir) == [Layout.started_file(dir, @last)]
    end

    # HOL-608 review: within one second the id's suffix is random; the stamp decides, as in
    # latest/2.
    test "a recorded run takes the mark of one killed in the same second", %{tmp_dir: dir} do
      killed(dir, "20261124T090000Z-ffff")

      Unfinished.track(dir, "20261124T090000Z-0001", fn ->
        recorded(dir, "20261124T090000Z-0001")
      end)

      assert marks(dir) == []
      assert Unfinished.latest(dir) == nil
    end

    test "a refused run leaves no mark, and keeps that of a run killed before it", %{tmp_dir: dir} do
      killed(dir, @next)

      for error <- [Error.usage("too many mutants"), Error.config("no such file")] do
        assert Unfinished.track(dir, @last, fn -> {:error, error} end) == {:error, error}
        assert marks(dir) == [Layout.started_file(dir, @next)]
      end

      assert %{run_id: @next} = Unfinished.latest(dir)
    end

    test "a run that could not be recorded, or raised, has ended whoever holds the lock", %{
      tmp_dir: dir
    } do
      {:ok, _lock} = Lock.acquire(dir, "server-1")
      error = Error.infrastructure("disk full", %{category: "filesystem", retry: false})

      assert Unfinished.track(dir, @next, fn -> {:error, error} end) == {:error, error}
      assert %{run_id: @next, state: :stopped} = Unfinished.latest(dir)

      assert_raise RuntimeError, "boom", fn ->
        Unfinished.track(dir, @last, fn -> raise "boom" end)
      end

      assert %{run_id: @last, state: :stopped} = Unfinished.latest(dir)
    end

    test "ended/2 ends the marks of the runs under one lock, and only those", %{tmp_dir: dir} do
      {:ok, lock} = Lock.acquire(dir, "server-1")
      killed(dir, @next)
      Lock.release(lock)
      {:ok, other} = Lock.acquire(dir, "server-2")
      killed(dir, @last)

      assert Unfinished.ended(dir, "server-1") == :ok

      assert %{"ended" => true, "lock" => "server-1"} =
               Jason.decode!(File.read!(Layout.started_file(dir, @next)))

      assert %{"ended" => false} = Jason.decode!(File.read!(Layout.started_file(dir, @last)))
      Lock.release(other)
    end

    test "a store that is not prepared, or cannot be written, does not stop the run", %{
      tmp_dir: dir
    } do
      bare = Path.join(dir, "bare")
      assert Unfinished.track(bare, @next, fn -> {:ok, :run} end) == {:ok, :run}
      refute File.exists?(bare)

      full = Path.join(dir, "full")
      {:ok, :created} = Layout.ensure(full)
      File.write!(Layout.runs_dir(full), "a file")
      assert Unfinished.track(full, @next, fn -> {:ok, :run} end) == {:ok, :run}
      assert Unfinished.latest(full) == nil
    end
  end

  describe "latest/2" do
    test "names the newest, with the time its id holds", %{tmp_dir: dir} do
      assert Unfinished.latest(dir) == nil
      killed(dir, @next)
      killed(dir, @last)

      assert Unfinished.latest(dir) ==
               %{run_id: @last, started_at: "2026-11-25T09:00:00Z", state: :unknown}
    end

    test "passes over a run from before the latest recorded one, and one recorded since", %{
      tmp_dir: dir
    } do
      killed(dir, "20261122T000000Z-0a0a")
      killed(dir, @recorded)
      assert Unfinished.latest(dir) == nil
    end

    test "counts a run of the same second as the latest recorded one", %{tmp_dir: dir} do
      killed(dir, "20261123T150102Z-0001")
      assert %{run_id: "20261123T150102Z-0001"} = Unfinished.latest(dir)
    end

    test "reads the time of its id field by field", %{tmp_dir: dir} do
      killed(dir, "20261124T090807Z-0d0d")
      assert %{started_at: "2026-11-24T09:08:07Z"} = Unfinished.latest(dir)
    end

    test "passes over a run between two recorded ones", %{tmp_dir: dir} do
      recorded(dir, @last)
      killed(dir, @next)
      assert Unfinished.latest(dir) == nil
    end

    test "a lock it cannot read may still be held by its run", %{tmp_dir: dir} do
      {:ok, _lock} = Lock.acquire(dir, @next)
      killed(dir, @next)
      dead = [alive?: fn _pid -> false end]

      File.write!(Layout.lock_file(dir), "not a record")
      assert %{state: :unknown} = Unfinished.latest(dir, dead)

      File.rm!(Layout.lock_file(dir))
      File.mkdir!(Layout.lock_file(dir))
      assert %{state: :unknown} = Unfinished.latest(dir, dead)

      File.rmdir!(Layout.lock_file(dir))
      assert %{state: :stopped} = Unfinished.latest(dir, dead)
    end

    test "says stopped once the lock it ran under is gone, or another's", %{tmp_dir: dir} do
      {:ok, lock} = Lock.acquire(dir, @next)
      killed(dir, @next)
      assert %{state: :unknown} = Unfinished.latest(dir)
      assert %{state: :stopped} = Unfinished.latest(dir, alive?: fn _pid -> false end)

      # Another container's, whose process cannot be asked for: until its heartbeat is old.
      assert %{state: :unknown} = Unfinished.latest(dir, host: "elsewhere")
      late = DateTime.add(DateTime.utc_now(), 1, :hour)
      assert %{state: :stopped} = Unfinished.latest(dir, host: "elsewhere", now: late)

      Lock.release(lock)
      assert %{state: :stopped} = Unfinished.latest(dir)
      {:ok, _other} = Lock.acquire(dir, "server-2")
      assert %{state: :stopped} = Unfinished.latest(dir)
    end

    test "a mark it cannot read still names its run", %{tmp_dir: dir} do
      File.write!(Layout.started_file(dir, @next), "")
      assert %{run_id: @next, state: :unknown} = Unfinished.latest(dir)
    end

    test "passes over what is no mark, and a missing store", %{tmp_dir: dir} do
      File.write!(Path.join(Layout.runs_dir(dir), "notes.started"), "{}")
      File.write!(Path.join(Layout.runs_dir(dir), @next <> ".txt"), "{}")
      assert Unfinished.latest(dir) == nil
      assert Unfinished.latest(Path.join(dir, "none")) == nil
    end
  end
end
