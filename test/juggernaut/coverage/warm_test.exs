defmodule Juggernaut.Coverage.WarmTest do
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Config
  alias Juggernaut.Coverage.Warm

  @moduletag :tmp

  defp write!(dir, file, content) do
    path = Path.join(dir, file)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
  end

  defp project!(dir) do
    write!(dir, "lib/a.ex", "defmodule A do\n  def f, do: 1\nend\n")
    write!(dir, "test/a_test.exs", "a")
    write!(dir, "test/test_helper.exs", "ExUnit.start()")
    write!(dir, "README.md", "readme")
    write!(dir, "mix.lock", "%{}\n")
    dir
  end

  defp fingerprint(dir) do
    {:ok, config} = Config.load(dir, %{})
    Warm.fingerprint(config, ["test"])
  end

  defp record(fingerprint, keys, boot_keys) do
    %{
      fingerprint: fingerprint,
      tests: %{{ATest, :"test a"} => %{file: "test/a_test.exs"}},
      keys: MapSet.new(keys),
      boot_keys: MapSet.new(boot_keys)
    }
  end

  test "the fingerprint follows the code, the tests, test support, priv/ and the config",
       %{tmp_dir: dir} do
    project!(dir)
    base = fingerprint(dir)
    assert fingerprint(dir) == base

    # Documentation is not part of it.
    write!(dir, "README.md", "changed")
    assert fingerprint(dir) == base

    for {file, content} <- [
          {"lib/a.ex", "defmodule A do\n  def f, do: 2\nend\n"},
          {"lib/b/new.ex", "defmodule B do\nend\n"},
          {"test/a_test.exs", "weakened"},
          {"test/b_test.exs", "new"},
          {"test/test_helper.exs", "ExUnit.start(seed: 0)"},
          {"priv/data.txt", "1"},
          {".juggernaut.exs", "[workers: 1]"}
        ] do
      project!(dir)
      File.rm_rf!(Path.join(dir, "lib/b"))
      File.rm_rf!(Path.join(dir, "test/b_test.exs"))
      File.rm_rf!(Path.join(dir, "priv"))
      File.rm_rf!(Path.join(dir, ".juggernaut.exs"))
      assert fingerprint(dir) == base
      write!(dir, file, content)
      refute fingerprint(dir) == base, "#{file} should change the fingerprint"
    end
  end

  test "a record is read only at its fingerprint, and records there add up", %{tmp_dir: dir} do
    path = Path.join(dir, "coverage/warm.etf")
    assert Warm.read(path, "f1") == nil

    assert Warm.write(path, record("f1", ["a", "b"], ["b"])) == :ok
    assert %{keys: keys, boot_keys: boot} = Warm.read(path, "f1")
    assert keys == MapSet.new(["a", "b"]) and boot == MapSet.new(["b"])
    assert Warm.read(path, "f2") == nil

    # Another scope at the same fingerprint: its keys join; a key seen again takes its
    # newer boot membership.
    assert Warm.write(path, record("f1", ["b", "c"], ["c"])) == :ok
    assert %{keys: keys, boot_keys: boot} = Warm.read(path, "f1")
    assert keys == MapSet.new(["a", "b", "c"]) and boot == MapSet.new(["c"])

    # Another fingerprint replaces the record.
    assert Warm.write(path, record("f2", ["d"], [])) == :ok
    assert Warm.read(path, "f1") == nil
    assert %{keys: keys} = Warm.read(path, "f2")
    assert keys == MapSet.new(["d"])

    File.write!(path, "not a term")
    assert Warm.read(path, "f2") == nil
  end

  test "boot_keys/2: the boot keys among keys the record knows, or nil" do
    record = record("f", ["a", "b", "c"], ["b"])
    assert Warm.boot_keys(record, ["a", "c"]) == MapSet.new()
    assert Warm.boot_keys(record, ["a", "b"]) == MapSet.new(["b"])
    assert Warm.boot_keys(record, ["a", "z"]) == nil
  end

  test "a directory named like a source, or a file that is not one, is not code", %{
    tmp_dir: dir
  } do
    project!(dir)
    base = fingerprint(dir)
    File.mkdir_p!(Path.join(dir, "lib/odd.ex"))
    write!(dir, "lib/notes.txt", "not code")
    assert fingerprint(dir) == base
  end

  test "the record is written compressed", %{tmp_dir: dir} do
    path = Path.join(dir, "coverage/warm.etf")
    :ok = Warm.write(path, record("f1", ["a"], []))
    assert <<131, 80, _rest::binary>> = File.read!(path)
  end

  test "a key a later scope runs again leaves the boot set unless it is boot again", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "coverage/warm.etf")
    assert Warm.write(path, record("f1", ["a", "b"], ["a"])) == :ok
    assert Warm.write(path, record("f1", ["b"], ["b"])) == :ok
    assert %{boot_keys: boot} = Warm.read(path, "f1")
    assert boot == MapSet.new(["a", "b"])
  end
end
