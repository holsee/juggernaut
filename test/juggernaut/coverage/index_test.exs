defmodule Juggernaut.Coverage.IndexTest do
  use ExUnit.Case, async: true

  alias Juggernaut.Coverage.Index

  @moduletag tmp_dir: Juggernaut.TestPaths.tmp_dir_tag()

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
      %{key: "c", file: "lib/c.ex"}
    ]

    assert Index.keys_by_source(mutants) == %{"lib/a.ex" => ["a", "b"], "lib/c.ex" => ["c"]}
    assert Index.fingerprint(["a"]) != Index.fingerprint(["a", "b"])
  end

  test "update keeps current records, drops deleted test files, and starts over on new globals" do
    old = index(%{"test/a_test.exs" => record("ta"), "test/gone_test.exs" => record("tg")})
    probed = %{"test/b_test.exs" => record("tb")}

    assert Index.update(old, @current, probed) ==
             index(%{"test/a_test.exs" => record("ta"), "test/b_test.exs" => record("tb")})

    assert Index.update(%{old | globals: "g0"}, @current, probed) == index(probed)
    assert Index.update(nil, @current, probed) == index(probed)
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

    assert Index.read(path) == nil
    assert Index.write(path, index) == :ok
    assert Index.read(path) == index

    File.write!(path, "not a term")
    assert Index.read(path) == nil

    File.write!(path, :erlang.term_to_binary({:juggernaut_coverage_index, 3, %{}}))
    assert Index.read(path) == nil

    # Format 1 had no key sets: its hits cannot say which mutants they were probed for.
    v1 = {:juggernaut_coverage_index, 1, %{globals: "g1", files: index.files}}
    File.write!(path, :erlang.term_to_binary(v1))
    assert Index.read(path) == nil
  end

  test "an index that cannot be written is an infrastructure error", %{tmp_dir: dir} do
    blocker = Path.join(dir, "file")
    File.write!(blocker, "")

    assert {:error, %Juggernaut.Error{type: :infrastructure}} =
             Index.write(Path.join([blocker, "coverage", "index.etf"]), index(%{}))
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

    write.("test/test_helper.exs", "ExUnit.start(exclude: [:slow])")

    refute Index.current(root, ["test"], ["test/a_test.exs"], ["lib/a.ex"]).globals ==
             current.globals

    File.rm!(Path.join(root, "mix.lock"))

    assert %{sources: %{"lib/gone.ex" => "missing"}} =
             Index.current(root, ["test"], [], ["lib/gone.ex"])
  end
end
