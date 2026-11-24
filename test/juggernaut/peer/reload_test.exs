defmodule Juggernaut.Peer.ReloadTest do
  # Loads and purges modules of its own in this VM.
  use ExUnit.Case, async: false

  alias Juggernaut.Peer.Reload

  @moduletag :harness
  @moduletag tmp_dir: Juggernaut.TestPaths.tmp_dir_tag()

  # Compiles (without loading) a module whose `v/0` returns `value` into `dir/<module>.beam`.
  defp compile!(dir, module, value) do
    erl = Path.join(dir, "#{module}.erl")

    File.write!(erl, """
    -module(#{module}).
    -export([v/0, wait/1]).
    v() -> #{value}.
    wait(Pid) -> Pid ! in_old_code, receive go -> v() end.
    """)

    {:ok, ^module, binary} = :compile.file(to_charlist(erl), [:binary])
    path = Path.join(dir, "#{module}.beam")
    File.write!(path, binary)
    path
  end

  defp load!(path, module) do
    {:module, ^module} =
      path |> String.trim_trailing(".beam") |> to_charlist() |> :code.load_abs()
  end

  setup %{tmp_dir: dir} do
    module = :"jg_reload_#{System.unique_integer([:positive])}"
    ebin = Path.join(dir, "ebin")
    File.mkdir_p!(ebin)

    on_exit(fn ->
      :code.purge(module)
      :code.delete(module)
      :code.purge(module)
    end)

    %{root: dir, ebin: ebin, module: module}
  end

  test "a module whose beam changed under the root is loaded again", context do
    %{root: root, ebin: ebin, module: module} = context
    load!(compile!(ebin, module, 1), module)
    assert module.v() == 1
    assert Reload.run(root) == {:ok, []}

    compile!(ebin, module, 2)
    assert Reload.stale(root) == [module]
    assert Reload.run(root) == {:ok, [module]}
    assert module.v() == 2
    assert Reload.run(root) == {:ok, []}
  end

  test "modules outside the root are left alone", context do
    %{ebin: ebin, module: module} = context
    load!(compile!(ebin, module, 1), module)
    compile!(ebin, module, 2)
    assert Reload.run(Path.join(System.tmp_dir!(), "elsewhere")) == {:ok, []}
    assert module.v() == 1
  end

  test "old code still running asks for a recycle and loads nothing", context do
    %{root: root, ebin: ebin, module: module} = context
    load!(compile!(ebin, module, 1), module)
    parent = self()
    waiting = spawn(fn -> module.wait(parent) end)
    assert_receive :in_old_code

    # v2 makes the waiting process's v1 code old; loading v3 would have to purge it.
    load!(compile!(ebin, module, 2), module)
    compile!(ebin, module, 3)

    assert {:recycle, reason} = Reload.run(root)
    assert reason =~ "old code still running in :#{module}"
    assert module.v() == 2
    send(waiting, :go)
  end
end
