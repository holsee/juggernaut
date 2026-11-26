defmodule Juggernaut.Coverage.SelectionTest do
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Coverage.Selection

  @a1 {ATest, :"test one"}
  @a2 {ATest, :"test two"}
  @b1 {BTest, :"test three"}
  @inventory %{"test/a_test.exs" => [@a1, @a2], "test/b_test.exs" => [@b1]}

  test "the boot set goes to the boot lane whatever else hit it, keeping its warm selection" do
    labels = [{:test, @a1}, {:none, {:cast, "S"}}]

    assert Selection.select(labels, true, @inventory) ==
             %{
               selection: :boot,
               tests: :all,
               reason: "it runs while the app starts or the tests load",
               warm: Selection.select(labels, false, @inventory)
             }

    assert %{warm: %{selection: :tests, tests: [@a1]}} =
             Selection.select([{:test, @a1}], true, @inventory)

    assert %{warm: %{selection: :none}} = Selection.select([], true, @inventory)
  end

  test "an unattributed hit runs the suite, naming at most three reasons and counting the rest" do
    labels = [
      {:test, @a1},
      {:file, "test/a_test.exs"},
      {:none, {:cast, "S"}},
      {:none, {:info, "S"}},
      {:none, {:call, "S"}},
      {:none, {:process, "P"}},
      {:none, {:cast, "S"}}
    ]

    assert Selection.select(labels, false, @inventory) == %{
             selection: :suite,
             tests: :all,
             hits: [@a1],
             reason:
               "it runs outside any test: a call to S from a process no test owns; " <>
                 "a cast to S; a message to S (a timer, a broadcast or another) and 1 more"
           }
  end

  test "a hit owed to a file runs that file's tests and the tests that hit it" do
    assert Selection.select([{:file, "test/a_test.exs"}, {:test, @b1}], false, @inventory) ==
             %{
               selection: :file,
               tests: [@a1, @a2, @b1],
               hits: [@b1],
               reason:
                 "it runs outside any single test in test/a_test.exs " <>
                   "(setup_all, on_exit or a process they started): all 2 tests of that " <>
                   "file run, with 1 test of 1 other file that runs it"
             }

    # Only the file: nothing else is said to run.
    assert %{reason: reason} = Selection.select([{:file, "test/a_test.exs"}], false, @inventory)
    assert reason =~ "): all 2 tests of that file run"
    refute reason =~ "other file"
  end

  test "a suite or file selection keeps the tests that hit the site, once each, sorted" do
    labels = [{:test, @b1}, {:none, {:cast, "S"}}, {:test, @a2}, {:test, @b1}]
    assert %{selection: :suite, hits: [@a2, @b1]} = Selection.select(labels, false, @inventory)

    assert %{selection: :suite, hits: []} =
             Selection.select([{:none, {:cast, "S"}}], false, @inventory)

    assert %{selection: :file, hits: [@a1]} =
             Selection.select([{:file, "test/b_test.exs"}, {:test, @a1}], false, @inventory)
  end

  test "test hits select those tests, by atom or by string id, once each" do
    labels = [{:test, @a2}, {:test, {"Elixir.BTest", "test three"}}, {:test, @a2}]

    assert Selection.select(labels, false, @inventory) ==
             %{selection: :tests, tests: [@a2, @b1], reason: nil}
  end

  test "a test that is gone from the inventory is dropped; no test left is no coverage" do
    assert Selection.select([{:test, {"Elixir.Gone", "test gone"}}], false, @inventory) ==
             %{selection: :none, tests: [], reason: "no test runs it"}

    assert Selection.select([], false, @inventory).selection == :none
  end

  test "each unattributed kind reads as a sentence" do
    assert Selection.describe({:process, "Worker.init/1"}) ==
             "in Worker.init/1, a process no test owns"

    assert Selection.string_id(@a1) == {"Elixir.ATest", "test one"}
  end
end
