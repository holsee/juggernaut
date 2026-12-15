defmodule Juggernaut.CoverageTest do
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Coverage
  alias Juggernaut.Coverage.Index
  alias Juggernaut.Mutant

  defp mutant(id, switch), do: %Mutant{id: id, key: "key-#{id}", switch: switch, file: "lib/a.ex"}

  test "a test file costs what its last probe took, by the index read before the run" do
    record = &%{hash: "h", sources: %{}, keys: %{}, hit_sources: [], hits: %{}, us: &1}
    index = %Juggernaut.Coverage.Index{files: %{"test/a_test.exs" => record.(900)}}

    assert Coverage.costs(index) == %{"test/a_test.exs" => 900}
    assert Coverage.costs(nil) == %{}
  end

  test "the inventory keeps runnable tests by file, sorted" do
    tests = %{
      {A, :"test 2"} => %{file: "test/a_test.exs", line: 9, excluded?: false},
      {A, :"test 1"} => %{file: "test/a_test.exs", line: 3, excluded?: false},
      {A, :"test slow"} => %{file: "test/a_test.exs", line: 12, excluded?: true},
      {B, :"test 3"} => %{file: "test/b_test.exs", line: 2, excluded?: false}
    }

    assert Coverage.inventory(tests) == %{
             "test/a_test.exs" => [{A, :"test 1"}, {A, :"test 2"}],
             "test/b_test.exs" => [{B, :"test 3"}]
           }
  end

  test "sites map to their switched mutants; a switch with no live mutant is skipped" do
    one = mutant("one", 4)
    two = mutant("two", 5)

    assert Coverage.site_mutants(%{4 => [4, 5, 6], 9 => [9]}, [one, two]) ==
             %{4 => [one, two], 9 => []}
  end

  test "boot keys are the keys of the boot set's sites' mutants" do
    site_mutants = %{4 => [mutant("one", 4), mutant("two", 5)], 9 => [mutant("nine", 9)]}

    assert Coverage.boot_keys([4, 7], site_mutants) == MapSet.new(["key-one", "key-two"])
  end

  test "each mutant's selection comes from its key's labels and the boot keys" do
    one = mutant("one", 4)
    two = mutant("two", 5)
    three = mutant("three", 6)
    inventory = %{"test/a_test.exs" => [{A, :"test 1"}]}

    labels = %{
      "key-one" => [{:test, {"Elixir.A", "test 1"}}],
      "key-two" => [{:test, {A, :"test 1"}}]
    }

    assert %{
             "one" => %{selection: :tests, tests: [{A, :"test 1"}]},
             "two" => %{selection: :boot},
             "three" => %{selection: :none}
           } =
             Coverage.selections([one, two, three], labels, MapSet.new(["key-two"]), inventory)
  end

  # A pool worker that answers probe jobs: each test hits what `hits` gives it, and the
  # test process is sent every job.
  defmodule ProbeWorker do
    use GenServer

    def start_link(test, hits), do: GenServer.start_link(__MODULE__, {test, hits})

    @impl true
    def init(state), do: {:ok, state}

    @impl true
    def handle_call({:run, job, deadline_ms}, _from, {test, hits} = state) do
      send(test, {:job, job, deadline_ms})
      ids = job.only_test_ids |> Enum.sort()

      found = Enum.map(ids, hits)

      case :error in found do
        true ->
          {:reply, {:error, Juggernaut.Error.infrastructure("the peer is gone")}, state}

        false ->
          result = %{
            status: :ok,
            counts: %{failed: 0, run: length(ids)},
            hits: Enum.concat(found),
            us: 11 * length(ids),
            drift: []
          }

          {:reply, {:ok, result}, state}
      end
    end
  end

  describe "run/2" do
    @describetag :tmp

    setup %{tmp_dir: dir} do
      for {file, text} <- [
            {"lib/a.ex", "defmodule A do\nend\n"},
            {"test/a_test.exs", "a"},
            {"test/b_test.exs", "b"}
          ] do
        File.mkdir_p!(Path.join(dir, Path.dirname(file)))
        File.write!(Path.join(dir, file), text)
      end

      info = %{
        tests: %{
          {A, :"test 1"} => %{file: "test/a_test.exs", excluded?: false},
          {A, :"test slow"} => %{file: "test/a_test.exs", excluded?: true},
          {B, :"test 3"} => %{file: "test/b_test.exs", excluded?: false}
        },
        boot_sites: [6]
      }

      %{
        dir: dir,
        info: info,
        mutants:
          for(
            {id, switch} <- [{"one", 4}, {"two", 5}, {"three", 6}, {"seven", 7}],
            do: %{mutant(id, switch) | module: "Elixir.A", function: {:f, 0}}
          )
      }
    end

    # A's test hits site 4 (mutants one and two), B's job hits site 7; site 6 is booted.
    defp hits({A, :"test 1"}), do: [{4, {:test, {A, :"test 1"}}}]
    defp hits({B, :"test 3"}), do: [{7, :job}]

    defp current(dir),
      do: Index.current(dir, ["test"], ["test/a_test.exs", "test/b_test.exs"], ["lib/a.ex"])

    defp coverage(ctx, index, hits \\ &hits/1) do
      {:ok, worker} = ProbeWorker.start_link(self(), hits)

      Coverage.run(ctx.mutants,
        workers: [{1, worker}],
        info: ctx.info,
        sites: %{4 => [4, 5], 6 => [6], 7 => [7]},
        current: current(ctx.dir),
        index: index,
        seed: 3,
        timeout_ms: 500
      )
    end

    defp jobs do
      receive do
        {:job, job, deadline_ms} ->
          [{Enum.sort(job.only_test_ids), job.seed, job.timeout_ms, deadline_ms} | jobs()]
      after
        0 -> []
      end
    end

    test "with no index probes every runnable test file and selects each mutant from the hits",
         ctx do
      assert {:ok, result} = coverage(ctx, nil)

      assert result.stale == {:all, "there is no coverage index"}

      assert Enum.sort(jobs()) == [
               {[{A, :"test 1"}], 3, 500, 500},
               {[{B, :"test 3"}], 3, 500, 500}
             ]

      assert result.probed == %{
               "test/a_test.exs" => %{
                 hits: [{4, {:test, {A, :"test 1"}}}],
                 us: 11,
                 tests: 1,
                 worker: 1,
                 drift: []
               },
               "test/b_test.exs" => %{
                 hits: [{7, {:file, "test/b_test.exs"}}],
                 us: 11,
                 tests: 1,
                 worker: 1,
                 drift: []
               }
             }

      assert Index.labels(result.index) == %{
               "key-one" => [{:test, {"Elixir.A", "test 1"}}],
               "key-two" => [{:test, {"Elixir.A", "test 1"}}],
               "key-seven" => [{:file, "test/b_test.exs"}]
             }

      assert Map.keys(result.index.files) == ["test/a_test.exs", "test/b_test.exs"]
      assert Coverage.costs(result.index) == %{"test/a_test.exs" => 11, "test/b_test.exs" => 11}

      assert %{
               "one" => %{selection: :tests, tests: [{A, :"test 1"}]},
               "two" => %{selection: :tests, tests: [{A, :"test 1"}]},
               "three" => %{selection: :boot, warm: %{selection: :none}},
               "seven" => %{selection: :file, tests: [{B, :"test 3"}]}
             } = result.selections
    end

    test "with an index that is current probes nothing and selects from the index", ctx do
      assert {:ok, first} = coverage(ctx, nil)
      _first_jobs = jobs()

      assert {:ok, again} = coverage(ctx, first.index)
      assert again.stale == {:files, %{}}
      assert jobs() == []
      assert again.probed == %{}
      assert again.index == first.index
      assert again.selections == first.selections
    end

    test "probes again only the test file that changed", ctx do
      assert {:ok, first} = coverage(ctx, nil)
      _first_jobs = jobs()
      File.write!(Path.join(ctx.dir, "test/b_test.exs"), "b, changed")

      assert {:ok, again} = coverage(ctx, first.index)
      assert {:files, stale} = again.stale
      assert Map.keys(stale) == ["test/b_test.exs"]
      assert jobs() == [{[{B, :"test 3"}], 3, 500, 500}]
      assert Map.keys(again.probed) == ["test/b_test.exs"]
      assert again.selections == first.selections
    end

    test "a probe that fails is the run's error", ctx do
      failing = fn
        {B, _name} -> :error
        id -> hits(id)
      end

      assert {:error, error} = coverage(ctx, nil, failing)
      assert error.message =~ "the coverage probe failed on test/b_test.exs (worker 1)"
    end

    test "when everything is stale probes the slowest file of the last index first", ctx do
      assert {:ok, first} = coverage(ctx, nil)
      _first_jobs = jobs()
      index = first.index
      index = put_in(index.files["test/b_test.exs"].us, 900)
      File.mkdir_p!(Path.join(ctx.dir, "test/support"))
      File.write!(Path.join(ctx.dir, "test/support/helper.ex"), "h")

      assert {:ok, again} = coverage(ctx, index)
      assert again.stale == {:all, "test helpers, test support, config or mix.lock changed"}
      assert [{[{B, :"test 3"}], _, _, _}, {[{A, :"test 1"}], _, _, _}] = jobs()
    end

    test "a mutant new to the index probes again the files of its source", ctx do
      assert {:ok, first} = coverage(ctx, nil)
      _first_jobs = jobs()
      eight = %{mutant("eight", 8) | module: "Elixir.A", function: {:g, 0}}

      assert {:ok, again} = coverage(%{ctx | mutants: [eight | ctx.mutants]}, first.index)
      assert {:files, stale} = again.stale
      assert Map.keys(stale) == ["test/a_test.exs", "test/b_test.exs"]
      assert length(jobs()) == 2
    end
  end
end
