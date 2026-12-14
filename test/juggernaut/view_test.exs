defmodule Juggernaut.ViewTest do
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Fixtures
  alias Juggernaut.Result
  alias Juggernaut.View
  alias Juggernaut.View.JSON

  defp opts(extra \\ []), do: View.options!(extra)

  describe "options!/1" do
    test "fills defaults, nested thresholds included" do
      opts = View.options!(thresholds: [changed: 70])
      assert opts.thresholds == [core: 100, changed: 70, per: :file]
      assert opts.timeouts == :killed
      assert {opts.page, opts.per_page} == {1, 20}
    end

    test "passes validated options through and rejects invalid ones" do
      opts = View.options!([])
      assert View.options!(opts) == opts
      assert_raise ArgumentError, ~r/invalid view options/, fn -> View.options!(page: 0) end
      assert_raise ArgumentError, ~r/invalid view options/, fn -> View.options!(colour: true) end
    end

    test "validates maps too: a partial map gets its defaults, a bad one raises" do
      assert View.options!(%{page: 2}) == %{View.options!([]) | page: 2}

      assert_raise ArgumentError, ~r/invalid view options/, fn ->
        View.options!(%{per_page: 0})
      end
    end
  end

  # L4 of the 0.5.2 review (HOL-176): the warning a run gives of core patterns that name
  # nothing is in every document, so it is worded once.
  describe "unmatched_core_line/2" do
    defp unmatched(patterns),
      do: Fixtures.run(scope: %{kind: :files, ref: nil, files: [], unmatched_core: patterns})

    test "names the core patterns that matched nothing, and nothing when every one did" do
      assert View.unmatched_core_line(Fixtures.run()) == nil
      assert View.unmatched_core_line(unmatched([])) == nil

      assert View.unmatched_core_line(unmatched(["Gone.*"])) ==
               "the core pattern Gone.* names no source file under paths (less exclude), so " <>
                 "the code it means is held to the changed threshold, not the core one"

      assert View.unmatched_core_line(unmatched(["lib/biling/**", "Demo.Nope"]), &"`#{&1}`") ==
               "the core patterns `lib/biling/**`, `Demo.Nope` name no source file under " <>
                 "paths (less exclude), so the code they mean is held to the changed " <>
                 "threshold, not the core one"
    end
  end

  # HOL-185 (review F2): the core files that scored no mutant are named in every document
  # as stderr names them, worded once.
  describe "unscored_core_line/2" do
    defp unscored(files),
      do: Fixtures.run(scope: %{kind: :files, ref: nil, files: [], unscored_core: files})

    test "names the core files that scored no mutant, and nothing when every one did" do
      assert View.unscored_core_line(Fixtures.run()) == nil
      assert View.unscored_core_line(unscored([])) == nil

      assert View.unscored_core_line(unscored(["lib/s.ex"])) ==
               "the core file lib/s.ex scored no mutant: it holds no code Juggernaut mutates, " <>
                 "or every mutant in it was ignored, equivalent, not compiled or unproven, so " <>
                 "no test of it was measured"

      assert View.unscored_core_line(unscored(["lib/s.ex", "lib/t.ex"]), &"`#{&1}`") ==
               "the core files `lib/s.ex`, `lib/t.ex` scored no mutant: they hold no code " <>
                 "Juggernaut mutates, or every mutant in them was ignored, equivalent, not " <>
                 "compiled or unproven, so no test of them was measured"
    end
  end

  describe "widened_line/2" do
    defp widened(by, core),
      do:
        Fixtures.run(
          scope: %{kind: :changed, ref: "main", files: [], widened: %{by: by, core: core}}
        )

    test "says what widened the scope, or that nothing could be added; nil when unwidened" do
      assert View.widened_line(Fixtures.run()) == nil

      assert View.widened_line(widened(["config/a.exs", "mix.exs"], true)) ==
               {:widened,
                "config/a.exs, mix.exs changed, so the changed scope adds the core: a change " <>
                  "to test support, config, mix.exs, mix.lock, .juggernaut.exs or .gates.exs " <>
                  "can weaken any test without changing a source or test file"}

      assert View.widened_line(widened(["mix.exs"], false), &"`#{&1}`") ==
               {:warning,
                "`mix.exs` changed, which can weaken any test, but `core` names no source " <>
                  "file to add to the changed scope, so it tests nothing more: run --full " <>
                  "to test such a change"}
    end
  end

  # HOL-299: the changed tests the coverage index did not know were followed by name, a
  # guess at what they cover, so every document says which and by what.
  describe "followed_by_name_line/2" do
    defp followed(list),
      do: Fixtures.run(scope: %{kind: :changed, ref: "main", files: [], followed_by_name: list})

    test "names each test followed by name and what by, and nothing when there is none" do
      assert View.followed_by_name(Fixtures.run()) == []
      assert View.followed_by_name_line(Fixtures.run()) == nil
      assert View.followed_by_name_line(followed([])) == nil

      one = [%{test: "test/a_test.exs", sources: ["lib/a.ex"]}]
      assert View.followed_by_name(followed(one)) == one

      assert View.followed_by_name_line(followed(one)) ==
               "a changed test the coverage index does not know was followed by name, not " <>
                 "only by what it ran: test/a_test.exs by lib/a.ex (--require-index refuses one " <>
                 "whose coverage at the base is lost)"

      two = [
        %{test: "test/a_test.exs", sources: ["lib/a.ex", "src/a.ex"]},
        %{test: "test/x_test.exs", sources: []}
      ]

      assert View.followed_by_name_line(followed(two), &"`#{&1}`") ==
               "2 changed tests the coverage index does not know were followed by name, not " <>
                 "only by what they ran: `test/a_test.exs` by `lib/a.ex`, `src/a.ex`; " <>
                 "`test/x_test.exs` by nothing (--require-index refuses those whose coverage at " <>
                 "the base is lost)"
    end
  end

  # HOL-320: an index a run moved aside, in every document.
  describe "index_moved_aside_line/2" do
    test "names the index and what the run did without it; nothing without one" do
      assert View.index_moved_aside(Fixtures.run()) == nil
      assert View.index_moved_aside_line(Fixtures.run()) == nil

      old = "/p/_build/juggernaut-old-20261207T080000Z/coverage/index.etf"
      moved = Fixtures.run(scope: %{kind: :full, ref: nil, files: [], index_moved_aside: old})
      assert View.index_moved_aside(moved) == old

      assert View.index_moved_aside_line(moved, &"`#{&1}`") ==
               "the store was not one this Juggernaut can read or adopt, so it was moved " <>
                 "aside with its coverage index, `#{old}`, which this run did not use: changed " <>
                 "tests are followed by name and every test file is probed again (a store " <>
                 "that holds coverage/ alone, with an index this Juggernaut reads, is kept)"

      assert View.index_moved_aside_line(old) == View.index_moved_aside_line(moved)
    end
  end

  describe "harness_error_line/1" do
    test "says the run exits 3 and whether a retry helps; nothing without harness errors" do
      assert View.harness_error_line(Fixtures.harness_run(1)) ==
               "1 mutant hit a harness error, so the run exits 3 (not a verdict on the tests); category: control; a retry will not help until the cause is fixed"

      assert View.harness_error_line(Fixtures.run()) == nil
    end
  end

  describe "harness_error/2" do
    defp harness(reasons) do
      run = Fixtures.run()

      results =
        for {mutant, reason} <- Enum.zip(run.mutants, reasons), into: run.results do
          {mutant.id, %Result{mutant_id: mutant.id, status: :harness_error, reason: reason}}
        end

      View.harness_error(run.mutants, results)
    end

    test "nothing when no mutant hit a harness error" do
      run = Fixtures.run()
      assert View.harness_error(run.mutants, run.results) == nil
    end

    test "the category the harness errors share, and a retry only when each can pass" do
      assert harness(["no worker left to run it", "x (too_many_connections)"]) == %{
               category: "harness_error",
               retry: true,
               message: "2 mutants hit a harness error"
             }

      assert harness(["no worker left to run it", "no worker left to run it"]) == %{
               category: "pool",
               retry: true,
               message: "2 mutants hit a harness error"
             }

      assert harness(["no worker left to run it", "test fails without the mutant: t:1"]) ==
               %{
                 category: "harness_error",
                 retry: false,
                 message: "2 mutants hit a harness error"
               }

      assert %{category: "control", retry: false} =
               harness(["test fails without the mutant: t:1"])
    end
  end

  describe "next_page_command/3" do
    test "names the page size, so following it shows every survivor once" do
      items = Enum.to_list(1..7)

      seen =
        {1, 3}
        |> Stream.unfold(fn
          nil ->
            nil

          {page, per_page} ->
            {shown, info} = View.page(items, page, per_page)
            next = if info.more > 0, do: next_args(View.next_page_command("r1", info, :agent))
            {shown, next}
        end)
        |> Enum.concat()

      assert seen == items

      assert View.next_page_command("r1", %{page: 1, per_page: 20, total: 21, more: 1}, nil) ==
               "mix juggernaut.survivors --run r1 --page 2 --per-page 20"
    end

    defp next_args(command) do
      [_, page] = Regex.run(~r/--page (\d+)/, command)
      [_, per_page] = Regex.run(~r/--per-page (\d+)/, command)
      assert command =~ ~r/ --format agent\z/
      {String.to_integer(page), String.to_integer(per_page)}
    end
  end

  test "render/3 dispatches on the --format name" do
    run = Fixtures.run()

    for {format, view} <- [
          human: Juggernaut.View.Human,
          agent: Juggernaut.View.Agent,
          json: Juggernaut.View.MTE,
          markdown: Juggernaut.View.Markdown,
          github: Juggernaut.View.Github
        ] do
      assert IO.iodata_to_binary(View.render(format, run, [])) ==
               IO.iodata_to_binary(view.render(run, []))
    end

    assert IO.iodata_to_binary(View.render(:json, run, [])) =~ ~s("schemaVersion":"2")
  end

  describe "survivors/2" do
    test "lists survived and not covered mutants, by file and line" do
      ids = Fixtures.run() |> View.survivors(opts()) |> Enum.map(fn {m, _, s} -> {m.id, s} end)

      assert ids == [
               {"Client.backoff/1:integer:0a91c3e", :survived},
               {"Client.retry/2:return_value:5c2d7e1", :no_coverage}
             ]
    end

    test "lists timeout kills when timeouts are scored as survived, core first" do
      ids =
        Fixtures.run()
        |> View.survivors(opts(timeouts: :survived))
        |> Enum.map(fn {m, _, s} -> {m.id, s} end)

      assert hd(ids) == {"Grant.check/2:boolean:91aa0e2", :timeout}
      assert length(ids) == 3
    end

    test "a mutant without a result is not a survivor" do
      run = Fixtures.run()
      run = %{run | results: Map.delete(run.results, "Client.backoff/1:integer:0a91c3e")}
      assert [{%{id: "Client.retry/2:return_value:5c2d7e1"}, _, _}] = View.survivors(run, opts())
    end
  end

  test "unproven/1 lists files core first, then by name, each with its count and reason" do
    run = Fixtures.run()
    [mutant | _] = run.mutants

    mutants =
      for {file, core?, i} <- [
            {"lib/a.ex", false, 1},
            {"lib/c.ex", true, 2},
            {"lib/b.ex", false, 3}
          ],
          do: %{mutant | id: "m#{i}", file: file, core?: core?}

    results =
      Map.new(
        mutants,
        &{&1.id, %Result{mutant_id: &1.id, status: :unproven, reason: "#{&1.id}\nmore"}}
      )

    assert View.unproven(%{run | mutants: mutants, results: results}) == [
             %{file: "lib/c.ex", core?: true, count: 1, reason: "m2"},
             %{file: "lib/a.ex", core?: false, count: 1, reason: "m1"},
             %{file: "lib/b.ex", core?: false, count: 1, reason: "m3"}
           ]
  end

  test "survivor_status/2 maps each status" do
    assert View.survivor_status(%Result{mutant_id: "m", status: :survived}, :killed) == :survived

    assert View.survivor_status(%Result{mutant_id: "m", status: :no_coverage}, :killed) ==
             :no_coverage

    timeout = %Result{mutant_id: "m", status: :killed, kill_kind: :timeout}
    assert View.survivor_status(timeout, :survived) == :timeout
    assert View.survivor_status(timeout, :killed) == nil

    assert View.survivor_status(
             %Result{mutant_id: "m", status: :killed, kill_kind: :assertion},
             :survived
           ) == nil

    assert View.survivor_status(nil, :survived) == nil
  end

  describe "page/3" do
    test "slices and counts what is left" do
      assert View.page(Enum.to_list(1..5), 1, 2) ==
               {[1, 2], %{page: 1, per_page: 2, total: 5, more: 3}}

      assert View.page(Enum.to_list(1..5), 3, 2) ==
               {[5], %{page: 3, per_page: 2, total: 5, more: 0}}

      assert View.page(Enum.to_list(1..5), 9, 2) ==
               {[], %{page: 9, per_page: 2, total: 5, more: 0}}
    end
  end

  test "hash/1 and verify_command/2" do
    assert View.hash("Grant.check/2:relational:4be1c09") == "4be1c09"

    assert View.verify_command("Grant.check/2:relational:4be1c09", nil) ==
             "mix juggernaut.check 4be1c09"

    assert View.verify_command("A.f/1:integer:abc1234", :agent) ==
             "mix juggernaut.check abc1234 --format agent"
  end

  describe "suggested_test_file/3" do
    test "prefers the nearest miss's file" do
      run = Fixtures.run()
      mutant = Enum.find(run.mutants, &(&1.id == "Client.backoff/1:integer:0a91c3e"))
      result = run.results[mutant.id]
      assert View.suggested_test_file(mutant, result, []) == "test/demo/client_test.exs"
    end

    test "falls back to the conventional test file only when it exists" do
      run = Fixtures.run()
      mutant = Enum.find(run.mutants, &(&1.id == "Client.retry/2:return_value:5c2d7e1"))
      result = run.results[mutant.id]

      assert View.suggested_test_file(mutant, result, Fixtures.test_files()) ==
               "test/demo/client_test.exs"

      assert View.suggested_test_file(mutant, result, []) == nil
    end
  end

  test "conventional_test_file/1 and test_file/1" do
    assert View.conventional_test_file("lib/a/b.ex") == "test/a/b_test.exs"
    assert View.conventional_test_file("gates/x.ex") == "test/x_test.exs"
    assert View.conventional_test_file("apps/x/lib/a.ex") == "apps/x/test/a_test.exs"
    assert View.conventional_test_file("apps/x/lib/lib/a.ex") == "apps/x/test/lib/a_test.exs"
    assert View.test_file("test/a_test.exs:42") == "test/a_test.exs"
    assert View.test_file("test/a_test.exs") == "test/a_test.exs"
  end

  describe "excerpt/2" do
    test "starts at the enclosing def head and ends three lines below the mutant" do
      run = Fixtures.run()
      mutant = Enum.find(run.mutants, &(&1.id == "Client.backoff/1:integer:0a91c3e"))

      assert View.excerpt(mutant, Fixtures.sources()) == %{
               start_line: 104,
               lines: [
                 "  defp backoff(attempt) do",
                 "    cap =",
                 "    10",
                 "    Integer.pow(2, min(attempt, cap)) * 100",
                 "  end",
                 ""
               ]
             }
    end

    test "without a def head nearby, starts three lines above; clamps at the file's end" do
      mutant = %{
        hd(Fixtures.run().mutants)
        | file: "x.ex",
          location: %{start: {9, 1}, end: {9, 2}}
      }

      source = Enum.map_join(1..10, "\n", &"line #{&1}")
      assert %{start_line: 6, lines: lines} = View.excerpt(mutant, %{"x.ex" => source})
      assert lines == ["line 6", "line 7", "line 8", "line 9", "line 10"]

      beyond = %{mutant | location: %{start: {40, 1}, end: {40, 2}}}
      assert %{start_line: 7, lines: ["line 7" | _]} = View.excerpt(beyond, %{"x.ex" => source})
    end

    test "is nil without the source" do
      assert View.excerpt(hd(Fixtures.run().mutants), %{}) == nil
    end
  end

  test "phases/1 keeps run order" do
    assert [{"config", 12}, {"plan", 210} | _] = View.phases(Fixtures.run())
  end

  test "duration/1, percent/1 and count/3" do
    assert View.duration(850) == "850 ms"
    assert View.duration(3_120) == "3.1 s"
    assert View.duration(59_949) == "59.9 s"
    assert View.duration(59_950) == "1 min 00 s"
    assert View.duration(60_499) == "1 min 00 s"
    assert View.duration(60_500) == "1 min 01 s"
    assert View.duration(125_400) == "2 min 05 s"
    assert View.percent(nil) == "-"
    assert View.percent(97.44) == "97.4%"
    assert View.percent(100) == "100.0%"
    assert View.count(1, "result", "results") == "1 result"
    assert View.count(0, "result", "results") == "0 results"
  end

  test "scope/1 describes each scope kind" do
    run = Fixtures.run()
    assert View.scope(run) == "changed vs main (2 files)"
    assert View.scope(%{run | scope: %{kind: :since, ref: "v1", files: []}}) == "since v1"
    assert View.scope(%{run | scope: %{kind: :full, ref: nil, files: []}}) == "full"

    assert View.scope(%{run | scope: %{kind: :since, ref: "v1", files: ["a.ex"], core: true}}) ==
             "since v1 (1 file) + core"

    assert View.scope(%{run | scope: %{kind: :files, ref: nil, files: ["a.ex"]}}) ==
             "files (1 file)"
  end

  test "reused/1 labels the basis of the time" do
    assert View.reused(%{results: 0, recorded_ms: 0}) == nil
    text = View.reused(%{results: 2, recorded_ms: 3_020})
    assert text =~ "Reused 2 results (recorded run time 3.0 s;"
    assert text =~ "not measured in this run"
  end

  describe "JSON" do
    test "encode!/1 replaces invalid UTF-8 everywhere, keys included" do
      doc =
        JSON.object([
          {"a", <<"ok", 255>>},
          {"b", [<<0xC3>>, %{<<255>> => <<"x", 0xFF>>}]},
          {"c", 1}
        ])

      assert JSON.encode!(doc) == ~s({"a":"ok�","b":["�",{"�":"x�"}],"c":1})
    end

    test "leaves structs and other terms alone" do
      assert JSON.scrub(:atom) == :atom
      assert JSON.scrub(~D[2026-11-23]) == ~D[2026-11-23]
    end
  end

  describe "find_mutant/2" do
    test "finds a mutant by full id, hash or unique hex prefix of 4 or more" do
      run = Fixtures.run()

      for ref <- ["Client.backoff/1:integer:0a91c3e", "0a91c3e", "0a91"] do
        assert {:ok, %{id: "Client.backoff/1:integer:0a91c3e"}} = View.find_mutant(run, ref)
      end
    end

    test "an unknown, too short or non-hex reference is a usage error naming it" do
      run = Fixtures.run()

      for ref <- ["ffff", "0a9", "Client", "0A91"] do
        assert {:error, %Juggernaut.Error{type: :usage, message: message}} =
                 View.find_mutant(run, ref)

        assert message == "unknown mutant #{ref} in run 20261123T150102Z-7f3a"
      end
    end

    test "an ambiguous prefix lists every candidate" do
      run = Fixtures.run()
      [a, b | rest] = run.mutants
      run = %{run | mutants: [%{a | id: "A.f/1:x:abcd111"}, %{b | id: "B.g/1:y:abcd222"} | rest]}

      assert {:error, %Juggernaut.Error{message: message, details: details}} =
               View.find_mutant(run, "abcd")

      assert message =~
               "ambiguous mutant abcd in run 20261123T150102Z-7f3a: A.f/1:x:abcd111, B.g/1:y:abcd222"

      assert details.candidates == ["A.f/1:x:abcd111", "B.g/1:y:abcd222"]
      assert {:ok, %{id: "B.g/1:y:abcd222"}} = View.find_mutant(run, "abcd2")
    end

    test "result/2 is the mutant's result, or pending when it has none" do
      run = Fixtures.run()
      [first | _] = run.mutants
      assert View.result(run, first).status == :killed

      assert View.result(%{run | results: %{}}, first) ==
               %Result{mutant_id: first.id, status: :pending}
    end

    test "family/1 joins the operator and variant" do
      [first | _] = Fixtures.run().mutants
      assert View.family(first) == "relational:>="
      assert View.family(%{first | variant: nil}) == "relational"
    end
  end

  test "selection_text/1 explains each selection; a file selection is not one whole file" do
    for selection <- Result.selections(), do: assert(View.selection_text(selection) =~ ~r/\w/)

    # B8b: a file selection runs every test of the file the unattributed hits came from
    # and the tests of other files that ran the code too, so it is not "a whole test file".
    file = View.selection_text(:file)
    refute file =~ "whole test file"
    assert file =~ "every test of the test file"
    assert file =~ "tests of other files"
  end

  test "integration_only/2 lists the kills only an integration test made, core first" do
    run = Fixtures.run()

    assert [{%{id: "Grant.check/2:relational:4be1c09"}, _result}] =
             View.integration_only(run, opts())

    # A timeout kill scored as survived is a survivor, not an integration-only kill.
    boolean = "Grant.check/2:boolean:91aa0e2"
    results = Map.update!(run.results, boolean, &%{&1 | test_lane: :integration})
    both = %{run | results: results}
    assert both |> View.integration_only(opts()) |> length() == 2
    assert both |> View.integration_only(opts(timeouts: :survived)) |> length() == 1

    assert View.integration_only(%{run | results: %{}}, opts()) == []
  end
end
