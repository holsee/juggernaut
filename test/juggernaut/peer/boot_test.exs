defmodule Juggernaut.Peer.BootTest do
  use Juggernaut.UnitCase, async: true

  # Drives the worker-side harness (switch, recorder, snapshot) that a mutation worker
  # runs on: left out of Juggernaut's own mutation runs (test_helper.exs).
  @moduletag :harness

  alias Juggernaut.Peer.Boot

  @moduletag :tmp

  test "mark_switched/1 marks the progress file, and tolerates none or an unwritable one",
       %{tmp_dir: dir} do
    progress = Path.join(dir, "progress")
    assert Boot.mark_switched(progress) == :ok
    assert File.read!(progress) == "switched"

    assert Boot.mark_switched(nil) == :ok
    assert Boot.mark_switched(Path.join([dir, "progress", "below a file"])) == :ok
    refute File.exists?(Path.join([dir, "progress", "below a file"]))
  end

  describe "setup_steps/2" do
    test ":test_alias takes the alias's string steps that are not test itself" do
      aliases = [
        test: ["ecto.create --quiet", "ecto.migrate --quiet", "test", &Function.identity/1],
        setup: ["deps.get"]
      ]

      assert Boot.setup_steps(:test_alias, aliases) == [
               "ecto.create --quiet",
               "ecto.migrate --quiet"
             ]

      assert Boot.setup_steps(:test_alias, test: "test --cover") == []
      assert Boot.setup_steps(:test_alias, []) == []
    end

    test "a list is used as given" do
      assert Boot.setup_steps(["a", "b x"], test: ["c"]) == ["a", "b x"]
    end
  end

  describe "retried/4" do
    defp failing(times) do
      counter = :counters.new(1, [])

      run = fn task, args ->
        :counters.add(counter, 1, 1)
        send(self(), {:ran, task, args})
        if :counters.get(counter, 1) <= times, do: raise("down #{:counters.get(counter, 1)}")
      end

      {run, counter}
    end

    test "a step that succeeds runs once, with its arguments split" do
      {run, counter} = failing(0)
      assert Boot.retried(~s(ecto.create --quiet "a b"), 4, 0, run) == :ok
      assert :counters.get(counter, 1) == 1
      assert_received {:ran, "ecto.create", ["--quiet", "a b"]}
    end

    test "a step that fails is retried until it succeeds" do
      {run, counter} = failing(2)
      assert Boot.retried("ecto.create", 4, 0, run) == :ok
      assert :counters.get(counter, 1) == 3
    end

    test "a step that keeps failing fails after its retries with the last error" do
      {run, counter} = failing(100)

      assert Boot.retried("ecto.create", 4, 0, run) ==
               {:error, "ecto.create failed after 5 attempts: down 5"}

      assert :counters.get(counter, 1) == 5
    end

    test "a throw or exit counts as a failure" do
      assert {:error, "t failed after 1 attempt: ** (throw) :nope"} =
               Boot.retried("t", 0, 0, fn _task, _args -> throw(:nope) end)
    end
  end

  describe "stages/2" do
    test "runs each stage in order, timing each" do
      stages = [
        one: fn acc -> {:ok, Map.put(acc, :seen, [:one])} end,
        two: fn acc ->
          {:ok, acc |> Map.update!(:seen, &[:two | &1]) |> Map.put(:info, %{a: 1})}
        end
      ]

      assert {:ok, %{a: 1, clocks: clocks}} = Boot.stages(stages, %{clocks: %{}})
      assert Map.keys(clocks) |> Enum.sort() == [:one, :two]
    end

    test "the first error stops the boot, naming its stage" do
      stages = [
        one: fn _acc -> {:error, "no database"} end,
        two: fn _acc -> flunk("never runs") end
      ]

      assert Boot.stages(stages, %{clocks: %{}}) ==
               {:error, %{stage: :one, message: "no database"}}
    end

    test "a stage that raises, throws or exits is an error of that stage" do
      for fun <- [fn _ -> raise "boom" end, fn _ -> throw(:boom) end, fn _ -> exit(:boom) end] do
        assert {:error, %{stage: :bad, message: message}} =
                 Boot.stages([bad: fun], %{clocks: %{}})

        assert message =~ "boom"
      end
    end
  end

  test "test_files/2 keeps .exs files the filters keep, default *_test.exs", %{tmp_dir: dir} do
    for file <-
          ~w(test/a_test.exs test/sub/b_test.exs test/test_helper.exs test/c.exs other/d_test.exs) do
      path = Path.join(dir, file)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, "")
    end

    paths = [Path.join(dir, "test")]
    found = &Enum.map(&1, fn file -> Path.relative_to(file, dir) end)

    assert found.(Boot.test_files(paths, nil)) == ["test/a_test.exs", "test/sub/b_test.exs"]
    assert found.(Boot.test_files(paths, [~r/c\.exs$/])) == ["test/c.exs"]

    assert found.(Boot.test_files(paths, [&String.contains?(&1, "sub/"), ~r/a_test/])) ==
             ["test/a_test.exs", "test/sub/b_test.exs"]
  end

  test "all_schedulers/1 runs the function on every scheduler, then puts the count back" do
    online = System.schedulers_online()
    :erlang.system_flag(:schedulers_online, 1)

    try do
      assert Boot.all_schedulers(&System.schedulers_online/0) == System.schedulers()
      assert System.schedulers_online() == 1

      assert_raise RuntimeError, fn -> Boot.all_schedulers(fn -> raise "no" end) end
      assert System.schedulers_online() == 1
    after
      :erlang.system_flag(:schedulers_online, online)
    end
  end

  test "split_files/2 loads every file at boot, or the given ones and the others later" do
    all = ["test/a_test.exs", "test/b_test.exs", "test/c_test.exs"]
    assert Boot.split_files(all, nil) == {all, []}

    assert Boot.split_files(all, ["test/c_test.exs", "test/a_test.exs", "test/gone_test.exs"]) ==
             {["test/a_test.exs", "test/c_test.exs"], ["test/b_test.exs"]}
  end

  test "repo_databases/1 names each repo's database and skips modules that are not repos" do
    assert Boot.repo_databases([Juggernaut.FakeRepo, String, Juggernaut.NoSuchRepo]) ==
             ["jg_fake_test_jg1"]

    assert Boot.repo_databases([]) == []
  end

  test "peer_modules/0 names every worker module but Boot itself, so Mix's pruning spares them" do
    {:ok, modules} = :application.get_key(:juggernaut, :modules)

    worker =
      for module <- modules,
          String.starts_with?(Atom.to_string(module), "Elixir.Juggernaut.Peer."),
          module != Boot,
          do: module

    assert Juggernaut.Peer.Footprint in worker
    assert Enum.sort(Boot.peer_modules()) == Enum.sort(worker)
  end

  describe "kept/1" do
    test "runs the function in a process that outlives the call, so what it owns lasts" do
      table = :"jg_kept_#{System.unique_integer([:positive])}"
      assert Boot.kept(fn -> :ets.new(table, [:named_table, :public]) end) == table

      owner = :ets.info(table, :owner)
      assert is_pid(owner) and owner != self()
      assert Process.alive?(owner)
      on_exit(fn -> Process.exit(owner, :kill) end)
    end

    @tag :capture_log
    test "a function that raises is an error of the boot stage" do
      assert {:error, %{stage: :boot, message: message}} =
               Boot.kept(fn -> raise "no boot" end)

      assert message =~ "the boot process exited"
      assert message =~ "no boot"
    end
  end

  @tag :jg_boot_inventory
  test "inventory/2 lists each test with its file, line, exclusion and set tags" do
    inventory = Boot.inventory([__MODULE__], Path.expand("../../..", __DIR__))

    id =
      {__MODULE__,
       :"test inventory/2 lists each test with its file, line, exclusion and set tags"}

    assert %{
             file: "test/juggernaut/peer/boot_test.exs",
             line: line,
             excluded?: false,
             tags: tags
           } = inventory[id]

    assert :jg_boot_inventory in tags and :harness in tags
    refute :file in tags or :module in tags

    assert is_integer(line)
    assert map_size(inventory) == length(__MODULE__.__ex_unit__().tests)
  end

  # The fake test module is made in the test, not when the file loads: a worker of
  # Juggernaut's own run takes every loaded module with `__ex_unit__/0` as a test module,
  # and would try to run this one.
  test "inventory/2 lists only the tags set to something other than false or nil" do
    module = Module.concat(__MODULE__, "Tagged#{System.unique_integer([:positive])}")

    body =
      quote do
        def __ex_unit__ do
          tags = %{file: "/app/test/a_test.exs", line: 4, module: __MODULE__, test: :t}
          tags = Map.merge(tags, %{integration: true, slow: false, db: nil, kind: :e2e})
          %ExUnit.TestModule{name: __MODULE__, tests: [%ExUnit.Test{name: :t, tags: tags}]}
        end
      end

    Module.create(module, body, Macro.Env.location(__ENV__))

    on_exit(fn ->
      :code.purge(module)
      :code.delete(module)
    end)

    assert %{{^module, :t} => %{file: "test/a_test.exs", tags: [:integration, :kind]}} =
             Boot.inventory([module], "/app")
  end
end
