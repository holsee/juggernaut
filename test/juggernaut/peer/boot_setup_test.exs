defmodule Mix.Tasks.Juggernaut.BootSetupStep do
  @moduledoc false
  # A setup step that runs code of the project, as the test alias's `run priv/seeds.exs`
  # does.
  use Mix.Task

  @impl true
  def run(_args) do
    Juggernaut.FootprintTarget.total(1)
    :ok
  end
end

defmodule Juggernaut.Peer.BootSetupTest do
  # The armed state and the trace session are VM-wide.
  use Juggernaut.UnitCase, async: false

  # Drives the worker-side harness (switch, recorder, snapshot) that a mutation worker
  # runs on: left out of Juggernaut's own mutation runs (test_helper.exs).
  @moduletag :harness

  alias Juggernaut.FootprintTarget
  alias Juggernaut.Peer.Boot
  alias Juggernaut.Peer.Footprint
  alias Juggernaut.Peer.Reload

  setup do
    Footprint.disarm()
    on_exit(&Footprint.disarm/0)
  end

  defp acc(switch) do
    %{
      opts: %{switch: switch, setup: ["juggernaut.boot_setup_step"], retries: 0, backoff_ms: 0},
      project: [app: :juggernaut, aliases: []]
    }
  end

  # HOL-610, round 4: arming at the setup stage (round 3), which only the end-to-end file
  # checked before.
  test "what a setup step runs is in what started, and arming itself is not" do
    assert {:ok, _acc} = Boot.setup(acc(0))
    boot = Footprint.take_boot()

    ran =
      for {"test/support/footprint_target.ex", FootprintTarget, fun, arity} <- boot,
          do: {fun, arity}

    assert Enum.sort(ran) == [double: 1, total: 1]
    assert for({_source, _module, :module_info, _arity} = ref <- boot, do: ref) == []
  end

  test "a boot-lane worker counts nothing as it starts" do
    assert {:ok, _acc} = Boot.setup(acc(1))
    assert Footprint.take_boot() == :incomplete
  end

  # HOL-610, round 5: the :tests stage records `doctest Mod` as a doctest reference of the
  # file (the wiring after the test files load).
  @tag :tmp
  test "the tests stage records a doctested module as a doctest reference", %{tmp_dir: dir} do
    n = System.unique_integer([:positive])
    module = :"Elixir.JgBootDoc#{n}"
    app = :"jg_boot_doc_#{n}"
    File.mkdir_p!(Path.join(dir, "lib"))
    File.mkdir_p!(Path.join(dir, "test"))

    File.write!(
      Path.join(dir, "lib/d.ex"),
      "defmodule #{inspect(module)} do\n  @doc ~S'''\n  Doubles.\n\n      iex> " <>
        "#{inspect(module)}.double(3)\n      6\n  '''\n  def double(n), do: n * 2\nend\n"
    )

    File.write!(Path.join(dir, "test/d_test.exs"), """
    defmodule #{inspect(module)}Test do
      use ExUnit.Case, register: false
      doctest #{inspect(module)}
    end
    """)

    ebin = Path.join(dir, "ebin")

    # With docs, which a doctest is built from, whatever the suite compiles with.
    docs = Code.get_compiler_option(:docs)
    Code.put_compiler_option(:docs, true)

    {:ok, [^module], _warnings} =
      try do
        Kernel.ParallelCompiler.compile_to_path([Path.join(dir, "lib/d.ex")], ebin,
          return_diagnostics: true
        )
      after
        Code.put_compiler_option(:docs, docs)
      end

    true = :code.add_patha(String.to_charlist(ebin))

    :ok =
      :application.load(
        {:application, app,
         [description: ~c"doc", vsn: ~c"0", modules: [module], applications: []]}
      )

    acc = %{opts: %{switch: 1}, project: [app: app, test_paths: ["test"]]}

    assert {:ok, %{compile: compile}} = File.cd!(dir, fn -> Boot.tests(acc) end)
    assert compile.graph == %{"test/d_test.exs" => %{"lib/d.ex" => "doctest"}}

    # The stage remembered it (`Reload.remember/2`): a docs-only recompile recycles a warm
    # worker, as the doctest was built from the old docs.
    assert Reload.run(dir, []) == {:ok, []}
    source = File.read!(Path.join(dir, "lib/d.ex"))
    File.write!(Path.join(dir, "lib/d.ex"), String.replace(source, "Doubles.", "Twice."))
    Code.put_compiler_option(:docs, true)

    {:ok, [^module], _warnings} =
      try do
        Kernel.ParallelCompiler.compile_to_path([Path.join(dir, "lib/d.ex")], ebin,
          return_diagnostics: true
        )
      after
        Code.put_compiler_option(:docs, docs)
      end

    assert Reload.stale(dir) == []

    assert Reload.run(dir, []) ==
             {:recycle, "a module a test file compiled in changed: #{inspect(module)}"}
  after
    :code.del_path(String.to_charlist(Path.join(dir, "ebin")))
    # Nothing remembered of this test's modules.
    :ok = Reload.remember(Path.join(System.tmp_dir!(), "nothing"))
  end
end
