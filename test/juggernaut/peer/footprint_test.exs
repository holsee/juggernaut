defmodule Juggernaut.Peer.FootprintTest do
  # The armed state and the trace session are VM-wide.
  use Juggernaut.UnitCase, async: false

  # Drives the worker-side harness (switch, recorder, snapshot) that a mutation worker
  # runs on: left out of Juggernaut's own mutation runs (test_helper.exs).
  @moduletag :harness

  alias Juggernaut.FootprintTarget
  alias Juggernaut.Peer.Footprint

  @source "test/support/footprint_target.ex"

  setup do
    Footprint.disarm()
    on_exit(&Footprint.disarm/0)
  end

  defp target_refs(footprint),
    do: for({@source, FootprintTarget, fun, arity} <- footprint, do: {fun, arity})

  test "a measured run gives the functions it executed, private ones included" do
    Footprint.arm([FootprintTarget])

    assert {3, footprint} = Footprint.measure(true, [], fn -> FootprintTarget.total(1) end)
    assert Enum.sort(target_refs(footprint)) == [double: 1, total: 1]
  end

  test "each run starts from zero" do
    Footprint.arm([FootprintTarget])
    Footprint.measure(true, [], fn -> FootprintTarget.total(1) end)

    assert {:ok, footprint} = Footprint.measure(true, [], fn -> FootprintTarget.unused() end)
    assert target_refs(footprint) == [unused: 0]
  end

  test "calls from other processes count too" do
    Footprint.arm([FootprintTarget])

    {_result, footprint} =
      Footprint.measure(true, [], fn ->
        Task.await(Task.async(fn -> FootprintTarget.unused() end))
      end)

    assert {:unused, 0} in target_refs(footprint)
  end

  # HOL-610, round 2: what ran as the worker started, which every result rests on.
  test "what ran from arm_boot/1 on is taken once, and counting ends" do
    assert Footprint.arm_boot([:juggernaut]) == :ok
    FootprintTarget.total(1)
    boot = Footprint.take_boot()

    assert Enum.sort(target_refs(boot)) == [double: 1, total: 1]
    # Arming counts none of its own calls (HOL-610 round 3): else every module of the app
    # would be in the record, and any edit to any of them would drop the whole cache.
    assert for({_source, _module, :module_info, _arity} = ref <- boot, do: ref) == []
    assert {_result, nil} = Footprint.measure(false, [], fn -> FootprintTarget.unused() end)
    assert Footprint.take_boot() == :incomplete
  end

  test "an unmeasured run gives no footprint" do
    assert Footprint.measure(false, [], fn -> :ran end) == {:ran, nil}
  end

  test "modules_of/1 lists an application's loaded modules" do
    modules = Footprint.modules_of([:juggernaut])
    assert Juggernaut.Cache in modules
    assert FootprintTarget in modules
  end

  test "arming counts only modules whose source is under the current directory" do
    armed = Footprint.arm([FootprintTarget, Enum])

    assert Enum.all?(armed.functions, fn {module, _f, _a, _source} ->
             module == FootprintTarget
           end)

    assert {FootprintTarget, :total, 1, @source} in armed.functions
  end

  test "a module loaded again during the run makes the footprint incomplete" do
    Footprint.arm([FootprintTarget])

    {_result, footprint} =
      Footprint.measure(true, [], fn ->
        {:module, _} = :code.load_binary(FootprintTarget, ~c"", object_code())
        FootprintTarget.total(1)
      end)

    assert footprint == :incomplete
  after
    :code.purge(FootprintTarget)
    {:module, _} = :code.load_file(FootprintTarget)
  end

  # HOL-610, round 3: a test helper that compiles a module of the project again as the
  # tests load (Mimic.copy/1). A job gives no footprint then; the start counts every
  # function of the module as run, so the cache is still written and rests on them all.
  test "a module loaded again as the worker starts counts whole in what started" do
    assert Footprint.arm_boot([:juggernaut]) == :ok
    {:module, _} = :code.load_binary(FootprintTarget, ~c"", object_code())
    boot = Footprint.take_boot()

    assert is_list(boot)

    assert Enum.sort(target_refs(boot)) ==
             Enum.sort(for {f, a} <- FootprintTarget.module_info(:functions), do: {f, a})

    refute Enum.any?(boot, &match?({_source, Juggernaut.Cache, _f, _a}, &1))
  after
    :code.purge(FootprintTarget)
    {:module, _} = :code.load_file(FootprintTarget)
  end

  # HOL-610, round 4: a test may leave the worker's working directory elsewhere; the
  # sources are still named from where the worker started.
  test "arming again after the working directory moved names the sources from the start" do
    assert Footprint.arm_boot([:juggernaut]) == :ok
    _boot = Footprint.take_boot()

    {_result, footprint} =
      File.cd!(System.tmp_dir!(), fn ->
        Footprint.measure(true, [:juggernaut], fn -> FootprintTarget.total(1) end)
      end)

    assert Enum.sort(target_refs(footprint)) == [double: 1, total: 1]
  end

  defp object_code do
    {FootprintTarget, binary, _file} = :code.get_object_code(FootprintTarget)
    binary
  end
end
