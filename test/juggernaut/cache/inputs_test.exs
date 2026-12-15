defmodule Juggernaut.Cache.InputsTest do
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Cache.Inputs

  @moduletag :tmp

  defp inputs(opts \\ []) do
    Inputs.new(
      Keyword.get(opts, :globals, "g1"),
      Keyword.get(opts, :config, "fp"),
      Keyword.get(opts, :index, "ig"),
      Keyword.get(opts, :priv, [{"priv/repo/seeds.exs", String.duplicate("a", 64)}]),
      Keyword.get(opts, :data, [{"data/a.txt", String.duplicate("b", 64)}]),
      Keyword.get(opts, :env, [{"FLAG", String.duplicate("d", 64)}]),
      Keyword.get(opts, :protocols, [{"Enumerable", String.duplicate("e", 64)}]),
      Keyword.get(opts, :boot, %{"lib/a.ex" => %{"sha" => "s", "functions" => %{"A|f/0" => "h"}}})
    )
    |> Inputs.with_loads(
      Keyword.get(opts, :loads, [{"test/z_test.exs", String.duplicate("f", 64)}])
    )
  end

  test "keeps a short hash of each file" do
    assert %{priv: %{"priv/repo/seeds.exs" => "aaaaaaaaaaaaaaaa"}} = inputs()
  end

  test "round trips through the cache directory; anything else reads as none",
       %{tmp_dir: dir} do
    assert Inputs.read(dir) == nil
    assert Inputs.write(dir, inputs()) == :ok
    assert Inputs.read(dir) == inputs()

    File.write!(Inputs.file(dir), ~s({"format": 2, "globals": "g"}))
    assert Inputs.read(dir) == nil
    File.write!(Inputs.file(dir), ~s({"format": 1, "globals": "g", "priv": 3}))

    assert %{globals: "g", priv: %{}, data: %{}, config: nil, protocols: %{}, loads: %{}} =
             Inputs.read(dir)

    File.write!(Inputs.file(dir), ~s({"format": 1, "globals": 5}))
    assert Inputs.read(dir) == nil
  end

  describe "changed/2" do
    test "says nothing when the globals are the same, and so when there were none" do
      assert Inputs.changed(inputs(), inputs()) == nil
      assert Inputs.changed(nil, inputs()) == "nothing has been cached yet"
      assert Inputs.changed(nil, inputs(), false) == "nothing has been cached yet"
      assert Inputs.changed(inputs(), inputs(), true) == nil
    end

    test "with results cached but no record of their inputs, says they predate 0.5.0" do
      assert Inputs.changed(nil, inputs(), true) ==
               "the cache was written before 0.5.0 (or its inputs.json was removed), so " <>
                 "what changed cannot be named; once after an upgrade from 0.4 this is expected"
    end

    test "names each part that changed, and the files" do
      previous = inputs()

      assert Inputs.changed(previous, inputs(globals: "g2", env: [{"FLAG", "unset"}])) ==
               "environment variables changed: FLAG"

      assert %{env: %{"FLAG" => "dddddddddddddddd"}} = previous

      assert Inputs.changed(previous, inputs(globals: "g2", config: "fp2")) ==
               "the configuration changed (.juggernaut.exs, Juggernaut, Elixir, OTP or mix.lock)"

      assert Inputs.changed(previous, inputs(globals: "g2", index: "ig2")) ==
               "mix.lock, config/ or the test support changed"

      assert Inputs.changed(previous, inputs(globals: "g2", priv: [])) ==
               "priv/ changed: priv/repo/seeds.exs"

      assert Inputs.changed(previous, inputs(globals: "g2", protocols: [{"Enumerable", "f"}])) ==
               "protocol implementations changed: Enumerable"

      data = for i <- 1..7, do: {"data/#{i}.txt", "c"}

      assert Inputs.changed(previous, inputs(globals: "g2", data: data)) ==
               "data files changed: data/1.txt, data/2.txt, data/3.txt, data/4.txt, " <>
                 "data/5.txt and 3 more"

      assert Inputs.changed(previous, inputs(globals: "g2", boot: %{})) ==
               "the code that ran as the workers started changed: lib/a.ex"

      assert Inputs.changed(previous, inputs(globals: "g2", loads: [])) ==
               "what the test files run as they load changed: test/z_test.exs"

      assert %{loads: %{"test/z_test.exs" => "ffffffffffffffff"}} = previous

      assert Inputs.changed(previous, inputs(globals: "g2")) == "the cache inputs changed"
    end
  end
end
