defmodule Juggernaut.Peer.ReloadTest do
  # Loads and purges modules of its own in this VM.
  use Juggernaut.UnitCase, async: false

  alias Juggernaut.Peer.Reload

  @moduletag :harness
  @moduletag :tmp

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
    assert Reload.run(root, []) == {:ok, []}

    compile!(ebin, module, 2)
    assert Reload.stale(root) == [module]
    assert Reload.run(root, []) == {:ok, [module]}
    assert module.v() == 2
    assert Reload.run(root, []) == {:ok, []}
  end

  test "modules outside the root are left alone", context do
    %{ebin: ebin, module: module} = context
    load!(compile!(ebin, module, 1), module)
    compile!(ebin, module, 2)
    assert Reload.run(Path.join(System.tmp_dir!(), "elsewhere"), []) == {:ok, []}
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

    assert {:recycle, reason} = Reload.run(root, [])
    assert reason =~ "old code still running in :#{module}"
    assert module.v() == 2
    send(waiting, :go)
  end

  # HOL-610 B1: what a worker's start did stays in its state, so new code in what ran then
  # needs a fresh start; hot loading would keep the state the old code made.
  test "a changed module whose file ran as the worker started asks for a recycle", context do
    %{root: root, ebin: ebin, module: module} = context
    load!(compile!(ebin, module, 1), module)
    compile!(ebin, module, 2)
    other = {"elsewhere.ex", Elsewhere, :run, 0}

    File.cd!(root, fn ->
      ran = {Path.join("ebin", "#{module}.erl"), module, :v, 0}
      assert {:recycle, reason} = Reload.run(root, [other, ran])
      assert reason == "the code that ran as the worker started changed: ebin/#{module}.erl"
      assert {:recycle, reason} = Reload.run(root, :incomplete)
      assert reason =~ "what ran as the worker started is not known"
      assert {:recycle, _unknown} = Reload.run(root, nil)
      assert module.v() == 1

      assert Reload.run(root, [other]) == {:ok, [module]}
      assert module.v() == 2
      assert Reload.run(root, :incomplete) == {:ok, []}
    end)
  end

  # HOL-610, round 4: a test may leave the worker's working directory elsewhere.
  test "what ran at the start is matched under the root, wherever the working directory is",
       context do
    %{root: root, ebin: ebin, module: module} = context
    load!(compile!(ebin, module, 1), module)
    compile!(ebin, module, 2)
    ran = {Path.join("ebin", "#{module}.erl"), module, :v, 0}

    File.cd!(System.tmp_dir!(), fn ->
      assert {:recycle, reason} = Reload.run(root, [ran])
      assert reason =~ "ebin/#{module}.erl"
    end)
  end

  # HOL-610, round 4: a module the test helper loads from memory (Mimic.copy/1) has no
  # path, and its code never matches its beam; what counts is whether the beam changed
  # since the worker started.
  test "a module loaded from memory recycles the worker only once its beam changes", context do
    %{root: root, ebin: ebin, module: module} = context
    path = compile!(ebin, module, 1)
    # Its code in memory is a proxy of another version, as Mimic's is.
    proxy = Path.join(System.tmp_dir!(), "proxy-#{module}")
    File.mkdir_p!(proxy)
    compile!(proxy, module, 99)

    {:module, ^module} =
      :code.load_binary(module, ~c"", File.read!(Path.join(proxy, "#{module}.beam")))

    assert :code.which(module) == ~c""
    assert File.exists?(path)

    Code.prepend_path(ebin)
    on_exit(fn -> Code.delete_path(ebin) end)
    assert Reload.remember(root) == :ok
    assert Reload.run(root, []) == {:ok, []}
    assert module.v() == 99

    compile!(ebin, module, 2)
    assert {:recycle, reason} = Reload.run(root, [])
    assert reason == "a module loaded from memory changed: #{inspect(module)}"
    assert module.v() == 99
  end
end
