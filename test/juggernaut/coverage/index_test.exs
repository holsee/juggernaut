defmodule Juggernaut.Coverage.IndexTest do
  use ExUnit.Case, async: true

  alias Juggernaut.Coverage.Index

  @moduletag :tmp_dir

  @current %{
    globals: "g1",
    sources: %{"lib/a.ex" => "a1", "lib/b.ex" => "b1"},
    tests: %{"test/a_test.exs" => "ta", "test/b_test.exs" => "tb"}
  }

  defp record(hash, opts \\ []) do
    %{
      hash: hash,
      sources: Keyword.get(opts, :sources, @current.sources),
      hit_sources: Keyword.get(opts, :hit_sources, ["lib/a.ex"]),
      hits: Keyword.get(opts, :hits, %{}),
      us: 10
    }
  end

  defp index(files), do: %Index{globals: "g1", files: files}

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
  end

  test "update keeps current records, drops deleted test files, and starts over on new globals" do
    old = index(%{"test/a_test.exs" => record("ta"), "test/gone_test.exs" => record("tg")})
    probed = %{"test/b_test.exs" => record("tb")}

    assert Index.update(old, @current, probed) ==
             index(%{"test/a_test.exs" => record("ta"), "test/b_test.exs" => record("tb")})

    assert Index.update(%{old | globals: "g0"}, @current, probed) == index(probed)
    assert Index.update(nil, @current, probed) == index(probed)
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

    File.write!(path, :erlang.term_to_binary({:juggernaut_coverage_index, 2, %{}}))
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
