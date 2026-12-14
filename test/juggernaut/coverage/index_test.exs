defmodule Juggernaut.Coverage.IndexTest do
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Cache.Footprint
  alias Juggernaut.Coverage.Index

  @moduletag :tmp

  @current %{
    globals: "g1",
    sources: %{"lib/a.ex" => "a1", "lib/b.ex" => "b1"},
    tests: %{"test/a_test.exs" => "ta", "test/b_test.exs" => "tb"},
    keys: %{"lib/a.ex" => ["ka1", "ka2"], "lib/b.ex" => ["kb1"]}
  }

  defp fps(keys), do: Map.new(keys, fn {source, list} -> {source, Index.fingerprint(list)} end)
  defp sets(keys), do: Map.new(keys, fn {_source, list} -> {Index.fingerprint(list), list} end)

  defp record(hash, opts \\ []) do
    %{
      hash: hash,
      sources: Keyword.get(opts, :sources, @current.sources),
      keys: opts |> Keyword.get(:keys, @current.keys) |> fps(),
      hit_sources: Keyword.get(opts, :hit_sources, ["lib/a.ex"]),
      hits: Keyword.get(opts, :hits, %{}),
      us: 10
    }
  end

  defp index(files, key_sets \\ sets(@current.keys)),
    do: %Index{globals: "g1", files: files, key_sets: key_sets}

  describe "stale/2" do
    test "no index, or changed globals, probes everything" do
      assert Index.stale(nil, @current) == {:all, "there is no coverage index"}

      assert Index.stale(%Index{globals: "g0", files: %{}}, @current) ==
               {:all, "test helpers, test support, config or mix.lock changed"}
    end

    test "a new or changed test file is stale; an unchanged one is not" do
      index = index(%{"test/a_test.exs" => record("ta"), "test/old_test.exs" => record("to")})

      assert Index.stale(index, @current) == {:files, %{"test/b_test.exs" => "new test file"}}

      index = index(%{"test/a_test.exs" => record("old"), "test/b_test.exs" => record("tb")})

      assert Index.stale(index, @current) ==
               {:files, %{"test/a_test.exs" => "the test file changed"}}
    end

    test "a changed source re-probes only the test files that hit it" do
      sources = %{"lib/a.ex" => "a0", "lib/b.ex" => "b1"}

      index =
        index(%{
          "test/a_test.exs" => record("ta", sources: sources, hit_sources: ["lib/a.ex"]),
          "test/b_test.exs" => record("tb", sources: sources, hit_sources: ["lib/b.ex"])
        })

      assert Index.stale(index, @current) ==
               {:files, %{"test/a_test.exs" => "it covers lib/a.ex, which changed"}}
    end

    test "a test file probed before a source was mutated is stale" do
      index =
        index(%{
          "test/a_test.exs" => record("ta", sources: %{"lib/a.ex" => "a1"}),
          "test/b_test.exs" => record("tb")
        })

      assert Index.stale(index, @current) ==
               {:files, %{"test/a_test.exs" => "lib/b.ex was not mutated when probed"}}
    end

    test "mutants the index was not probed for make every test file stale, " <>
           "although sources and tests are unchanged" do
      # Probed when lib/a.ex had one mutant; another operator now adds ka2 on that site.
      probed = %{"lib/a.ex" => ["ka1"], "lib/b.ex" => ["kb1"]}

      index =
        index(
          %{
            "test/a_test.exs" => record("ta", keys: probed, hit_sources: ["lib/a.ex"]),
            "test/b_test.exs" => record("tb", keys: probed, hit_sources: [])
          },
          sets(probed)
        )

      reason = "lib/a.ex has mutants it was not probed for"

      assert Index.stale(index, @current) ==
               {:files, %{"test/a_test.exs" => reason, "test/b_test.exs" => reason}}
    end

    test "a run over a subset of the mutants probed for is not stale" do
      index = index(%{"test/a_test.exs" => record("ta"), "test/b_test.exs" => record("tb")})
      subset = %{@current | keys: %{"lib/a.ex" => ["ka2"]}}

      assert Index.stale(index, subset) == {:files, %{}}
      assert Index.stale(index, Map.delete(@current, :keys)) == {:files, %{}}
    end
  end

  describe "stale/2 by function (B4: a one-line edit once re-probed the whole suite)" do
    # lib/a.ex defines A.f/1 and A.g/1. ka1 is a mutant of f, ka2 one of g.
    @f "Elixir.A|f/1"
    @g "Elixir.A|g/1"
    @a_v1 """
    defmodule A do
      def f(x), do: x + 1
      def g(x), do: x * 2
    end
    """

    defp functions(source), do: %{"lib/a.ex" => Footprint.file(source)}

    defp by_function(version, keys) do
      %{
        globals: "g1",
        sources: %{"lib/a.ex" => Footprint.sha(version)},
        tests: %{"test/f_test.exs" => "tf", "test/g_test.exs" => "tg", "test/x_test.exs" => "tx"},
        keys: %{"lib/a.ex" => keys},
        functions: functions(version),
        key_functions: %{"ka1" => @f, "ka2" => @g, "ka3" => @g, "kh1" => "Elixir.A|h/1"}
      }
    end

    defp probed(current, hit) do
      site_mutants = %{
        1 => [%{key: "ka1", file: "lib/a.ex", module: A, function: {:f, 1}}],
        2 => [%{key: "ka2", file: "lib/a.ex", module: A, function: {:g, 1}}]
      }

      files = %{"test/f_test.exs" => [1], "test/g_test.exs" => [2], "test/x_test.exs" => []}

      records =
        Map.new(files, fn {file, sites} ->
          hits = for site <- sites, site in hit, do: {site, {:test, {ATest, :"test one"}}}
          {file, Index.record(%{hits: hits, us: 1}, file, current, site_mutants)}
        end)

      Index.update(nil, current, records)
    end

    test "a record keeps the functions it ran and the functions that had mutants" do
      index = probed(by_function(@a_v1, ["ka1", "ka2"]), [1, 2])
      record = index.files["test/f_test.exs"]
      assert record.hit_functions == %{"lib/a.ex" => [@f]}
      assert record.site_functions == %{"lib/a.ex" => [@f, @g]}
      assert Map.keys(record.functions["lib/a.ex"]) == [@f, @g]
    end

    test "a record lists labels, sources and functions sorted and once each" do
      mutant = fn key, file, module, fun ->
        %{key: key, file: file, module: module, function: {fun, 1}}
      end

      site_mutants = %{
        1 => [mutant.("kg", "lib/b.ex", B, :g)],
        2 => [mutant.("kh", "lib/b.ex", B, :h)],
        3 => [mutant.("kf", "lib/b.ex", B, :f)],
        4 => [mutant.("kc", "lib/c.ex", C, :f)],
        5 => [mutant.("ka", "lib/a.ex", A, :f)]
      }

      test = &{:test, {ATest, &1}}
      # Site 9 has no mutant now.
      hits = [{1, test.(:b)}, {1, test.(:c)}, {1, test.(:a)}, {1, test.(:a)}, {9, test.(:a)}]
      hits = hits ++ for(site <- [2, 3, 4, 5, 3], do: {site, test.(:a)})

      current = %{
        globals: "g1",
        sources: %{},
        tests: %{"test/a_test.exs" => "ta"},
        keys: %{"lib/b.ex" => ["kg", "kh", "kf", "kg2", "new"]},
        # `h` is written by a macro, say, and no mutant is in lib/plain.ex.
        functions: %{
          "lib/b.ex" =>
            Footprint.file("defmodule B do\n  def f(x), do: x\n  def g(x), do: x\nend\n"),
          "lib/plain.ex" => Footprint.file("defmodule P do\n  def p, do: 1\nend\n")
        },
        key_functions: %{
          "kf" => "Elixir.B|f/1",
          "kg" => "Elixir.B|g/1",
          "kg2" => "Elixir.B|g/1",
          "kh" => "Elixir.B|h/1"
        }
      }

      of_b = ["Elixir.B|f/1", "Elixir.B|g/1", "Elixir.B|h/1"]
      result = %{hits: hits, us: 1}
      record = Index.record(result, "test/a_test.exs", current, site_mutants)
      assert record.hit_sources == ["lib/a.ex", "lib/b.ex", "lib/c.ex"]
      assert record.hits["kg"] == for(name <- ~w(a b c), do: {:test, {"Elixir.ATest", name}})
      assert record.hit_functions["lib/b.ex"] == of_b
      assert record.site_functions == %{"lib/b.ex" => of_b}

      # The hashes of every function written, run or with a mutant, by source file.
      assert Map.keys(record.functions["lib/plain.ex"]) == ["Elixir.P|p/0"]
      not_run = %{result | hits: []}
      record = Index.record(not_run, "test/a_test.exs", current, site_mutants)
      assert record.functions["lib/b.ex"] |> Map.keys() |> Enum.sort() == of_b

      # Without the keys no function is known to have had a mutant.
      without = Map.delete(current, :keys)
      assert Index.record(result, "test/a_test.exs", without, site_mutants).site_functions == %{}
    end

    test "an edit in one function re-probes only the test files that ran it" do
      index = probed(by_function(@a_v1, ["ka1", "ka2"]), [1, 2])
      edited = String.replace(@a_v1, "x * 2", "x * 3")
      # The edit gives g a new mutant key, as a one-line change does.
      current = by_function(edited, ["ka1", "ka3"])

      assert Index.stale(index, current) ==
               {:files,
                %{"test/g_test.exs" => "it covers Elixir.A|g/1 in lib/a.ex, which changed"}}
    end

    test "an edit to a function without mutants re-probes every test file that hit the file" do
      # A.k/1 has no mutants: a test file may run it to reach sites it never hit.
      with_k = String.replace(@a_v1, "end\n", "  def k(x), do: f(x)\nend\n")
      index = probed(by_function(with_k, ["ka1", "ka2"]), [1, 2])
      assert Map.has_key?(index.files["test/f_test.exs"].functions["lib/a.ex"], "Elixir.A|k/1")

      reason = "it covers lib/a.ex, where Elixir.A|k/1, which had no mutants, changed"
      # x_test hit nothing in lib/a.ex, so it is kept.
      stale = {:files, %{"test/f_test.exs" => reason, "test/g_test.exs" => reason}}

      edited = String.replace(with_k, "do: f(x)", "do: g(x)")
      assert Index.stale(index, by_function(edited, ["ka1", "ka2"])) == stale
      # Removing it counts too; the file as probed re-probes nothing.
      assert Index.stale(index, by_function(@a_v1, ["ka1", "ka2"])) == stale
      assert Index.stale(index, by_function(with_k, ["ka1", "ka2"])) == {:files, %{}}
    end

    test "new mutants in a function that had none re-probe the test files that hit the file" do
      index = probed(by_function(@a_v1, ["ka1", "ka2"]), [1, 2])
      added = String.replace(@a_v1, "end\n", "  def h(x), do: x - 1\nend\n")
      current = by_function(added, ["ka1", "ka2", "kh1"])
      reason = "lib/a.ex has mutants it was not probed for in Elixir.A|h/1, which had none then"

      assert Index.stale(index, current) ==
               {:files, %{"test/f_test.exs" => reason, "test/g_test.exs" => reason}}
    end

    test "a new operator's mutants in a function a test file never ran keep it" do
      index = probed(by_function(@a_v1, ["ka1", "ka2"]), [1, 2])
      current = by_function(@a_v1, ["ka1", "ka2", "ka3"])

      assert Index.stale(index, current) ==
               {:files,
                %{
                  "test/g_test.exs" =>
                    "lib/a.ex has mutants it was not probed for in Elixir.A|g/1"
                }}
    end
  end

  test "the index probed once and then for new mutants gives the new mutants labels" do
    one = {:test, {ATest, :"test one"}}
    result = %{hits: [{1, one}], us: 5}
    first = %{@current | keys: %{"lib/a.ex" => ["k-arith"]}, tests: %{"test/a_test.exs" => "ta"}}
    arith = %{key: "k-arith", file: "lib/a.ex"}
    rel = %{key: "k-rel", file: "lib/a.ex"}

    index =
      Index.update(nil, first, %{
        "test/a_test.exs" => Index.record(result, "test/a_test.exs", first, %{1 => [arith]})
      })

    second = %{first | keys: %{"lib/a.ex" => ["k-arith", "k-rel"]}}

    assert Index.stale(index, second) ==
             {:files, %{"test/a_test.exs" => "lib/a.ex has mutants it was not probed for"}}

    record = Index.record(result, "test/a_test.exs", second, %{1 => [arith, rel]})

    labels =
      second |> then(&Index.update(index, &1, %{"test/a_test.exs" => record})) |> Index.labels()

    assert labels["k-rel"] == [{:test, {"Elixir.ATest", "test one"}}]
  end

  test "keys_by_source groups mutant keys by file, sorted and once each" do
    mutants = [
      %{key: "b", file: "lib/a.ex"},
      %{key: "a", file: "lib/a.ex"},
      %{key: "a", file: "lib/a.ex"},
      %{key: "c", file: "lib/a.ex"},
      %{key: "c", file: "lib/c.ex"}
    ]

    assert Index.keys_by_source(mutants) == %{"lib/a.ex" => ["a", "b", "c"], "lib/c.ex" => ["c"]}
    assert Index.fingerprint(["a"]) != Index.fingerprint(["a", "b"])
  end

  test "update keeps current records, drops deleted test files, and starts over on new globals" do
    old = index(%{"test/a_test.exs" => record("ta"), "test/gone_test.exs" => record("tg")})
    probed = %{"test/b_test.exs" => record("tb")}

    # What each has seen besides is in "what a test was ever seen to cover" below.
    update = &%{Index.update(&1, @current, probed) | seen: %{}}

    assert update.(old) ==
             index(%{"test/a_test.exs" => record("ta"), "test/b_test.exs" => record("tb")})

    assert update.(%{old | globals: "g0"}) == index(probed)
    assert update.(nil) == index(probed)
  end

  # HOL-461: the index keeps all each test was ever seen to cover, to follow a changed
  # test, apart from the records, which select tests.
  describe "what a test was ever seen to cover" do
    @a "test/a_test.exs"
    @rules "rules"
    @whole Map.put(@current, :whole, @rules)

    defp covering(hash, by_source),
      do: hash |> record() |> Map.merge(%{hit_functions: by_source, functions: %{}})

    defp covered(index, test \\ @a), do: index.seen[test].covered

    # The contents whole runs under `rules` probed, each with the tests they had.
    defp whole(index, rules \\ @rules),
      do: Map.new(Index.marks(index.seen[@a], rules), fn {hash, mark} -> {hash, mark.tests} end)

    test "a probe of a changed test adds to what the older content covered" do
      old = index(%{@a => covering("old", %{"lib/a.ex" => ["A|f/1", "A|h/0"]})})
      weak = covering("ta", %{"lib/a.ex" => ["A|e/0", "A|f/1"], "lib/b.ex" => ["B|g/0"]})
      once = Index.update(old, @current, %{@a => weak})

      assert covered(once) == %{
               "lib/a.ex" => ["A|e/0", "A|f/1", "A|h/0"],
               "lib/b.ex" => ["B|g/0"]
             }

      # The record is the last probe's, so staleness and selection are as they were.
      assert once.files[@a] == weak
      assert Index.update(once, @current, %{@a => weak}) == once
      assert covered(Index.update(once, @current, %{@a => covering("ta", %{})})) == covered(once)
    end

    test "a deleted test and changed globals lose nothing" do
      covered = %{"lib/a.ex" => ["A|f/1"]}
      gone = "test/gone_test.exs"
      old = index(%{gone => covering("tg", covered), @a => covering("ta", covered)})

      for old <- [old, %{old | globals: "g0"}] do
        updated = old |> Index.update(@current, %{}) |> Index.update(@current, %{})
        assert covered(updated, gone) == covered
        assert covered(updated) == covered
        refute Map.has_key?(updated.files, gone)
      end
    end

    test "a file known whole stays whole" do
      whole = record("ta", hit_sources: ["lib/a.ex"])
      part = covering("ta", %{"lib/a.ex" => ["A|f/1"]})

      for {first, second} <- [{whole, part}, {part, whole}] do
        updated = Index.update(index(%{@a => first}), @current, %{@a => second})
        assert covered(updated) == %{"lib/a.ex" => :all}
      end
    end

    test "an index without seen has seen what its records hold, and none nothing" do
      index = index(%{@a => covering("ta", %{"lib/a.ex" => ["A|f/1"]}), "b" => record("tb")})

      assert Index.seen(index) == %{
               @a => %{covered: %{"lib/a.ex" => ["A|f/1"]}, whole: %{}},
               "b" => %{covered: %{"lib/a.ex" => :all}, whole: %{}}
             }

      assert Index.seen(nil) == %{}
    end

    test "it never selects a test" do
      marks = %{@rules => %{"ta" => %{tests: :every_test, sources: []}}}
      seen = %{@a => %{covered: %{"lib/a.ex" => :all}, whole: marks}}
      index = %{index(%{}) | seen: seen}
      assert Index.labels(index) == %{}
      assert {:files, %{@a => "new test file"}} = Index.stale(index, @current)
    end

    test "a content is whole once a whole run probed it, and stays so" do
      part = Index.update(nil, @current, %{@a => record("ta")})
      assert whole(part) == %{}

      full = Index.update(part, @whole, %{@a => record("ta")})
      assert whole(full) == %{"ta" => :every_test}
      # A whole run that did not probe the other test says nothing of it.
      refute Map.has_key?(full.seen, "test/b_test.exs")

      edited = put_in(@current.tests[@a], "ta2")
      later = Index.update(full, edited, %{@a => record("ta2")})
      assert whole(later) == %{"ta" => :every_test}

      again = Index.update(later, Map.put(edited, :whole, @rules), %{@a => record("ta2")})
      assert whole(again) == %{"ta" => :every_test, "ta2" => :every_test}
    end

    test "a content some of whose tests were excluded says so until every test was probed" do
      excluded = Map.put(@whole, :excluded, [@a, @a])
      some = Index.update(nil, excluded, %{@a => record("ta")})
      assert whole(some) == %{"ta" => :some_tests}

      every = Index.update(some, @whole, %{@a => record("ta")})
      assert whole(every) == %{"ta" => :every_test}
      assert whole(Index.update(every, excluded, %{@a => record("ta")})) == %{"ta" => :every_test}

      # One whose every test is excluded is never probed: there is no more to learn.
      none = Index.update(nil, excluded, %{})
      mark = %{tests: :some_tests, sources: []}
      assert none.seen == %{@a => %{covered: %{}, whole: %{@rules => %{"ta" => mark}}}}
      assert Index.update(nil, Map.delete(excluded, :whole), %{}).seen == %{}
      assert Index.update(nil, %{excluded | whole: nil}, %{}).seen == %{}
    end

    # Review 0.6.0-461 B1: a path the config gained has code no earlier run looked for.
    test "a content is whole under the rules of the run that probed it alone" do
      other = Map.put(@current, :whole, "other rules")
      records = %{@a => record("ta"), "test/b_test.exs" => record("tb")}
      index = Index.update(nil, @whole, records)
      assert whole(index, "other rules") == %{}
      assert Index.stale(index, @whole) == {:files, %{}}

      reason = "no run has probed it for every source file"
      assert {:files, %{@a => ^reason}} = Index.stale(index, other)

      both = Index.update(index, other, %{@a => record("ta")})
      assert whole(both) == %{"ta" => :every_test}
      assert whole(both, "other rules") == %{"ta" => :every_test}
    end

    # Review 0.6.0-461 B1: the code of a source file that moved is followed nowhere.
    test "a whole content names the source files its test ran, until a whole run probes it again" do
      sources = &Index.marks(&1.seen[@a], @rules)["ta"].sources
      ran = fn files -> %{@a => record("ta", hit_sources: files)} end
      index = Index.update(nil, @whole, ran.(["lib/a.ex", "lib/b.ex"]))
      assert sources.(index) == ["lib/a.ex", "lib/b.ex"]

      # lib/b.ex moved: a whole run probes the test again, and no other run does.
      moved = %{@whole | sources: %{"lib/a.ex" => "a1"}}
      part = Map.delete(moved, :whole)
      reason = "it covered lib/b.ex, which has no mutants now"
      assert {:files, %{@a => ^reason}} = Index.stale(index, moved)
      assert {:files, stale} = Index.stale(index, part)
      refute Map.has_key?(stale, @a)

      assert sources.(Index.update(index, part, ran.(["lib/a.ex"]))) == ["lib/a.ex", "lib/b.ex"]
      again = Index.update(index, moved, ran.(["lib/a.ex"]))
      assert sources.(again) == ["lib/a.ex"]
      assert {:files, stale} = Index.stale(again, moved)
      refute Map.has_key?(stale, @a)

      # With some tests excluded since, the older mark stays only while its files are there.
      excluded = &Map.put(&1, :excluded, [@a])
      kept = Index.update(index, excluded.(@whole), ran.([]))
      assert whole(kept) == %{"ta" => :every_test}
      assert sources.(kept) == sources.(index)
      lost = Index.update(index, excluded.(moved), ran.(["lib/a.ex"]))
      assert whole(lost) == %{"ta" => :some_tests}
      assert sources.(lost) == ["lib/a.ex"]
    end

    test "a whole run probes every test whose content no whole run has" do
      records = %{@a => record("ta"), "test/b_test.exs" => record("tb")}
      part = Index.update(nil, @current, records)
      assert Index.stale(part, @current) == {:files, %{}}

      reason = "no run has probed it for every source file"

      assert Index.stale(part, @whole) ==
               {:files, %{@a => reason, "test/b_test.exs" => reason}}

      assert Index.stale(index(records), @whole) == Index.stale(part, @whole)

      excluded = Map.put(@whole, :excluded, [@a])
      full = Index.update(part, excluded, records)
      assert Index.stale(full, excluded) == {:files, %{}}

      assert Index.stale(full, @whole) ==
               {:files, %{@a => "some of its tests were excluded when it was probed"}}

      assert Index.stale(Index.update(full, @whole, records), @whole) == {:files, %{}}
    end

    test "a file's hash is its content's", %{tmp_dir: dir} do
      File.write!(Path.join(dir, "a"), "a")
      assert Index.file_hash(dir, "a") == Index.content_hash("a")
      assert Index.file_hash(dir, "none") == "missing"
    end
  end

  test "update keeps the key sets records refer to and drops the others" do
    old_keys = %{"lib/a.ex" => ["ka1"], "lib/b.ex" => ["kb1"]}
    gone_keys = %{"lib/a.ex" => ["gone"], "lib/b.ex" => ["kb1"]}

    old =
      index(
        %{
          "test/a_test.exs" => record("ta", keys: old_keys),
          "test/gone_test.exs" => record("tg", keys: gone_keys)
        },
        Map.merge(sets(old_keys), sets(gone_keys))
      )

    updated = Index.update(old, @current, %{"test/b_test.exs" => record("tb")})
    assert updated.key_sets == Map.merge(sets(old_keys), sets(@current.keys))
  end

  test "a probed file's site hits become hits by mutant key, with string test ids" do
    site_mutants = %{
      4 => [%{key: "k4a", file: "lib/b.ex"}, %{key: "k4b", file: "lib/b.ex"}],
      9 => [%{key: "k9", file: "lib/a.ex"}]
    }

    result = %{
      hits: [
        {4, {:test, {ATest, :"test one"}}},
        {4, {:file, "test/a_test.exs"}},
        {9, {:none, {:cast, "S"}}},
        {12, {:test, {ATest, :"test one"}}}
      ],
      us: 77
    }

    one = {:test, {"Elixir.ATest", "test one"}}

    assert Index.record(result, "test/a_test.exs", @current, site_mutants) == %{
             hash: "ta",
             sources: @current.sources,
             keys: fps(@current.keys),
             hit_sources: ["lib/a.ex", "lib/b.ex"],
             hits: %{
               "k4a" => [{:file, "test/a_test.exs"}, one],
               "k4b" => [{:file, "test/a_test.exs"}, one],
               "k9" => [{:none, {:cast, "S"}}]
             },
             us: 77
           }
  end

  test "labels are the union over test files, by key" do
    index =
      index(%{
        "test/a_test.exs" =>
          record("ta", hits: %{"k1" => [{:file, "a"}], "k2" => [{:file, "a"}]}),
        "test/b_test.exs" => record("tb", hits: %{"k1" => [{:file, "b"}, {:file, "a"}]})
      })

    labels = Index.labels(index)
    assert Enum.sort(labels["k1"]) == [{:file, "a"}, {:file, "b"}]
    assert labels["k2"] == [{:file, "a"}]
  end

  test "an index written is read back; a missing, corrupt or other-format file reads as none",
       %{tmp_dir: dir} do
    path = Path.join([dir, "coverage", "index.etf"])
    index = index(%{"test/a_test.exs" => record("ta")})
    marks = %{"rules" => %{"t0" => %{tests: :some_tests, sources: ["lib/a.ex"]}}}
    seen = %{covered: %{"lib/a.ex" => :all}, whole: marks}
    index = %{index | seen: %{"test/a_test.exs" => seen}}

    assert Index.read(path) == nil
    assert Index.write(path, index) == :ok
    assert Index.read(path) == index

    # 0.5.2 wrote no `seen` (HOL-461).
    data = Map.take(index, [:globals, :files, :key_sets])
    File.write!(path, :erlang.term_to_binary({:juggernaut_coverage_index, 4, data}))
    assert Index.read(path) == %{index | seen: %{}}

    File.write!(path, "not a term")
    assert Index.read(path) == nil

    File.write!(path, :erlang.term_to_binary({:juggernaut_coverage_index, 3, %{}}))
    assert Index.read(path) == nil

    # Format 1 had no key sets: its hits cannot say which mutants they were probed for.
    v1 = {:juggernaut_coverage_index, 1, %{globals: "g1", files: index.files}}
    File.write!(path, :erlang.term_to_binary(v1))
    assert Index.read(path) == nil
  end

  test "an index the file guard refuses is a sandbox error naming the index (HOL-166)", %{
    tmp_dir: dir
  } do
    File.mkdir_p!(Path.join(dir, "elsewhere"))
    path = Path.join([dir, "elsewhere", "..", "index.etf"])

    assert {:error, %Juggernaut.Error{category: "sandbox", details: details}} =
             Index.write(path, index(%{}))

    assert details.caller == "the coverage index"
    refute File.exists?(Path.join(dir, "index.etf"))
  end

  test "an index that cannot be written is an infrastructure error", %{tmp_dir: dir} do
    blocker = Path.join(dir, "file")
    File.write!(blocker, "")

    path = Path.join([blocker, "coverage", "index.etf"])

    assert {:error, %Juggernaut.Error{type: :infrastructure} = error} =
             Index.write(path, index(%{}))

    assert error.message == "cannot write #{path}: :enotdir"
    assert error.category == "filesystem"
    assert error.retry == false
    assert error.details == %{}
  end

  test "an index is written compressed", %{tmp_dir: dir} do
    path = Path.join(dir, "index.etf")
    :ok = Index.write(path, index(%{}))
    assert <<131, 80, _rest::binary>> = File.read!(path)
  end

  test "current hashes test files, mutated sources, and every other input as globals",
       %{tmp_dir: root} do
    write = fn file, content ->
      path = Path.join(root, file)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, content)
    end

    write.("mix.lock", "lock")
    write.("config/config.exs", "import Config")
    write.("test/test_helper.exs", "ExUnit.start()")
    write.("test/a_test.exs", "a")
    write.("lib/a.ex", "defmodule A, do: nil")

    current = Index.current(root, ["test"], ["test/a_test.exs"], ["lib/a.ex"])
    sha = &Base.encode16(:crypto.hash(:sha256, &1), case: :lower)
    assert current.tests == %{"test/a_test.exs" => sha.("a")}
    assert current.sources == %{"lib/a.ex" => sha.("defmodule A, do: nil")}

    write.("test/a_test.exs", "a edited")

    assert Index.current(root, ["test"], ["test/a_test.exs"], ["lib/a.ex"]).globals ==
             current.globals

    # A file whose name starts with a dot is one of the others too.
    write.("test/support/.fixture", "1")
    dotted = Index.current(root, ["test"], ["test/a_test.exs"], ["lib/a.ex"]).globals
    refute dotted == current.globals
    File.rm!(Path.join(root, "test/support/.fixture"))

    write.("test/test_helper.exs", "ExUnit.start(exclude: [:slow])")

    refute Index.current(root, ["test"], ["test/a_test.exs"], ["lib/a.ex"]).globals ==
             current.globals

    File.rm!(Path.join(root, "mix.lock"))

    assert %{sources: %{"lib/gone.ex" => "missing"}} =
             Index.current(root, ["test"], [], ["lib/gone.ex"])
  end
end
