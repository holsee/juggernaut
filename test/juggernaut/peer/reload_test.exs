defmodule Juggernaut.Peer.ReloadTest do
  # Loads and purges modules of its own in this VM.
  use Juggernaut.UnitCase, async: false

  alias Juggernaut.Peer.Reload

  @moduletag :harness
  @moduletag :tmp

  # Compiles (without loading) a module whose `v/0` returns `value` into `dir/<module>.beam`.
  # `note` goes in an attribute, which is not code, as a doc is not.
  defp compile!(dir, module, value, note \\ "") do
    erl = Path.join(dir, "#{module}.erl")

    File.write!(erl, """
    -module(#{module}).
    -note("#{note}").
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
      # Nothing remembered of this test's modules.
      :ok = Reload.remember(Path.join(System.tmp_dir!(), "nothing"))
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

  # HOL-610, round 5: a test file was compiled against a module at start (a macro, a
  # doctest built from its docs); hot loading the module would keep the old test.
  test "a module a test file compiled in recycles the worker on any change to its beam",
       context do
    %{root: root, ebin: ebin, module: module} = context
    load!(compile!(ebin, module, 1), module)
    source = Path.join("ebin", "#{module}.erl")
    assert Reload.remember(root, %{"test/a_test.exs" => %{source => "compile"}}) == :ok
    assert Reload.run(root, []) == {:ok, []}

    # Not its code: as a doc edit changes only the Docs chunk.
    compile!(ebin, module, 1, "edited")
    assert Reload.stale(root) == []
    assert {:recycle, reason} = Reload.run(root, [])
    assert reason == "a module a test file compiled in changed: #{inspect(module)}"
  end

  test "a doctested module recycles the worker on a docs-only recompile", context do
    %{root: root, ebin: ebin, module: module} = context
    load!(compile!(ebin, module, 1), module)
    source = Path.join("ebin", "#{module}.erl")
    assert Reload.remember(root, %{"test/a_test.exs" => %{source => "doctest"}}) == :ok
    assert Reload.run(root, []) == {:ok, []}

    compile!(ebin, module, 1, "edited")
    assert Reload.stale(root) == []
    assert {:recycle, reason} = Reload.run(root, [])
    assert reason == "a module a test file compiled in changed: #{inspect(module)}"
  end

  # HOL-610, round 6: the worker's application spec is the one it loaded at start, so a
  # module added since would never be counted, and a deleted one would stay loaded.
  test "an application whose module list changed under the root recycles the worker",
       context do
    %{root: root, ebin: ebin, module: module} = context
    app = :"jg_reload_app_#{System.unique_integer([:positive])}"
    dotapp = Path.join(ebin, "#{app}.app")

    write_app = fn modules ->
      spec = {:application, app, [vsn: ~c"0.1.0", modules: modules, applications: [:kernel]]}
      File.write!(dotapp, :io_lib.format(~c"~p.~n", [spec]))
    end

    other = :"#{module}_other"
    write_app.([module, other])
    true = Code.prepend_path(ebin)
    :ok = Application.load(app)

    on_exit(fn ->
      Application.unload(app)
      Code.delete_path(ebin)
    end)

    load!(compile!(ebin, module, 1), module)
    assert Reload.run(root, []) == {:ok, []}

    # The same modules in another order: no change.
    write_app.([other, module])
    assert Reload.run(root, []) == {:ok, []}

    # One added.
    write_app.([module, other, :"#{module}_new"])

    assert Reload.run(root, []) ==
             {:recycle, "the modules of an application changed: #{inspect(app)}"}

    # One deleted.
    write_app.([module])

    assert Reload.run(root, []) ==
             {:recycle, "the modules of an application changed: #{inspect(app)}"}
  end

  test "an application outside the root is left alone", %{root: root} do
    app = :"jg_reload_app_#{System.unique_integer([:positive])}"
    elsewhere = Path.join(System.tmp_dir!(), "jg_reload_#{app}")
    File.mkdir_p!(elsewhere)
    dotapp = Path.join(elsewhere, "#{app}.app")

    spec = fn modules ->
      {:application, app, [vsn: ~c"0.1.0", modules: modules, applications: [:kernel]]}
    end

    File.write!(dotapp, :io_lib.format(~c"~p.~n", [spec.([])]))
    true = Code.prepend_path(elsewhere)
    :ok = Application.load(app)

    on_exit(fn ->
      Application.unload(app)
      Code.delete_path(elsewhere)
      File.rm_rf!(elsewhere)
    end)

    File.write!(dotapp, :io_lib.format(~c"~p.~n", [spec.([:jg_reload_none])]))
    assert Reload.run(root, []) == {:ok, []}
  end

  test "a module a test file uses through its exports recycles the worker on a code change",
       context do
    %{root: root, ebin: ebin, module: module} = context
    load!(compile!(ebin, module, 1), module)
    source = Path.join("ebin", "#{module}.erl")
    assert Reload.remember(root, %{"test/a_test.exs" => %{source => "export"}}) == :ok

    compile!(ebin, module, 1, "edited")
    assert Reload.run(root, []) == {:ok, []}

    compile!(ebin, module, 2)
    assert {:recycle, reason} = Reload.run(root, [])
    assert reason == "a module a test file compiled in changed: #{inspect(module)}"
    assert module.v() == 1
  end

  # HOL-610, round 6: a file a test file read as it compiled (a document it doctests, an
  # `@external_resource`): the worker built its tests from it at start.
  test "a test file's external resource recycles the worker once it changes", context do
    %{root: root} = context
    doc = Path.join(root, "docs/d.md")
    File.mkdir_p!(Path.dirname(doc))
    File.write!(doc, "iex> 1\n1\n")
    externals = %{"test/d_test.exs" => ["docs/d.md"]}
    assert Reload.remember(root, %{}, externals) == :ok
    assert Reload.run(root, []) == {:ok, []}

    File.write!(doc, "iex> 1\n2\n")

    assert Reload.run(root, []) ==
             {:recycle, "a file a test file was compiled from changed: docs/d.md"}

    File.rm!(doc)

    assert Reload.run(root, []) ==
             {:recycle, "a file a test file was compiled from changed: docs/d.md"}
  end

  # HOL-610, round 6: an edit that adds or removes a mutant renumbers the later files of the
  # run, so a module whose source did not change in the checkout is compiled again.
  test "a recycle for a module whose source is unchanged in the checkout says renumbered",
       %{root: project, module: module} do
    sandbox = Path.join(project, "_build/juggernaut/sandbox")
    ebin = Path.join(sandbox, "ebin")
    File.mkdir_p!(ebin)
    source = Path.join("ebin", "#{module}.erl")
    checkout = Path.join(project, source)
    File.mkdir_p!(Path.dirname(checkout))
    File.write!(checkout, "the project's own source\n")
    File.touch!(checkout, System.os_time(:second) - 60)

    load!(compile!(ebin, module, 1), module)
    assert Reload.remember(sandbox, %{"test/a_test.exs" => %{source => "compile"}}) == :ok
    ran = [{source, module, :v, 0}]

    # The sandbox's metamutant has other mutant numbers; the checkout's file is as it was.
    compile!(ebin, module, 2)
    assert {:recycle, reason} = Reload.run(sandbox, ran)

    assert reason ==
             "a module a test file compiled in was renumbered: #{inspect(module)} " <>
               "(its source is unchanged; an edit elsewhere renumbered its mutants)"

    assert Reload.remember(sandbox) == :ok
    assert {:recycle, reason} = Reload.run(sandbox, ran)

    assert reason ==
             "the code that ran as the worker started was renumbered: #{source} " <>
               "(its source is unchanged; an edit elsewhere renumbered its mutants)"

    # Edited in the checkout since the worker started: changed.
    File.touch!(checkout, System.os_time(:second) + 60)
    assert {:recycle, reason} = Reload.run(sandbox, ran)
    assert reason == "the code that ran as the worker started changed: #{source}"
  end
end
