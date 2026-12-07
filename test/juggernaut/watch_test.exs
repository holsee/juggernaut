defmodule Juggernaut.WatchTest do
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Watch

  @moduletag :tmp

  defp write(root, path, text) do
    full = Path.join(root, path)
    File.mkdir_p!(Path.dirname(full))
    File.write!(full, text)
  end

  test "a snapshot holds the files under the watched directories", %{tmp_dir: root} do
    write(root, "lib/a.ex", "a")
    write(root, "test/a_test.exs", "t")
    write(root, "other/b.ex", "b")

    assert root |> Watch.snapshot(["lib", "test", "config"]) |> Map.keys() |> Enum.sort() ==
             ["lib/a.ex", "test/a_test.exs"]
  end

  test "a snapshot reaches nested files, stamped with their posix mtime and size", %{
    tmp_dir: root
  } do
    write(root, "lib/deep/er/c.ex", "abc")
    File.touch!(Path.join(root, "lib/deep/er/c.ex"), 1_700_000_000)

    assert Watch.snapshot(root, ["lib"]) == %{"lib/deep/er/c.ex" => {1_700_000_000, 3}}
  end

  test "changes are the files added, changed or removed" do
    old = %{"lib/a.ex" => {1, 1}, "lib/b.ex" => {1, 1}, "lib/c.ex" => {1, 1}}
    new = %{"lib/a.ex" => {1, 1}, "lib/b.ex" => {2, 1}, "lib/d.ex" => {1, 1}}
    assert Watch.changes(old, new) == ["lib/b.ex", "lib/c.ex", "lib/d.ex"]
    assert Watch.changes(old, old) == []
  end

  test "the watched directories are the paths, the test paths and config" do
    config = struct(Juggernaut.Config, paths: ["lib"], test_paths: :project)
    assert Watch.dirs(config) == ["lib", "test", "config"]
    assert Watch.dirs(%{config | test_paths: ["spec", "lib"]}) == ["lib", "spec", "config"]
  end

  test "the loop calls back once a change has settled", %{tmp_dir: root} do
    write(root, "lib/a.ex", "a")
    parent = self()

    task =
      Task.async(fn ->
        Watch.loop(
          root,
          [
            dirs: ["lib"],
            runs: 1,
            poll_ms: 10,
            debounce_ms: 10,
            notify: &send(parent, {:watching, &1})
          ],
          &send(parent, {:changed, &1})
        )
      end)

    assert_receive {:watching, %{"lib/a.ex" => _}}, 5_000
    # Polls that find nothing changed keep watching.
    Process.sleep(50)
    write(root, "lib/b.ex", "b")
    assert_receive {:changed, ["lib/b.ex"]}, 5_000
    assert Task.await(task) == :ok
  end

  test "without poll and debounce options the loop polls every 500 ms and waits 300 ms", %{
    tmp_dir: root
  } do
    write(root, "lib/a.ex", "a")
    parent = self()

    task =
      Task.async(fn ->
        Watch.loop(root, [dirs: ["lib"], runs: 1, notify: &send(parent, {:watching, &1})], fn
          changed -> send(parent, {:changed, changed, System.monotonic_time(:millisecond)})
        end)
      end)

    assert_receive {:watching, _snapshot}, 5_000
    written = System.monotonic_time(:millisecond)
    write(root, "lib/b.ex", "b")
    assert_receive {:changed, ["lib/b.ex"], at}, 5_000
    # The change is reported only after it has been still for 300 ms.
    assert at - written >= 300
    assert Task.await(task, 5_000) == :ok
  end
end
