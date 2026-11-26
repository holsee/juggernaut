defmodule Juggernaut.Engine.ReuseTest do
  use Juggernaut.UnitCase, async: true

  import Juggernaut.CacheHelpers

  alias Juggernaut.Cache
  alias Juggernaut.Config
  alias Juggernaut.Engine.Reuse
  alias Juggernaut.Run
  alias Juggernaut.Store
  alias Juggernaut.Store.Layout
  alias Juggernaut.Triage

  setup do
    root = project!()
    on_exit(fn -> File.rm_rf!(root) end)
    {:ok, config} = Config.load(root, %{})
    %{root: root, config: config}
  end

  # A git runner answering `status`, `ls-files` and `rev-parse` as given.
  defp git(status, tracked \\ "mix.exs\n", head \\ {:ok, "c0ffee\n"}) do
    fn
      ["status" | _], _root -> status
      ["ls-files" | _], _root -> {:ok, tracked}
      ["rev-parse" | _], _root -> head
      _args, _root -> {:error, "unexpected"}
    end
  end

  defp request(ctx, lane, git, opts \\ []) do
    Map.merge(
      %{root: ctx.root, config: ctx.config, lane: lane, git: git, cache: true},
      Map.new(opts)
    )
  end

  describe "start/2" do
    test "a clean gate run may write the cache, at the full commit", ctx do
      assert {:ok, reuse} = Reuse.start(request(ctx, :gate, git({:ok, ""})), ["test"])
      assert reuse.mode == :read_write and reuse.writable? and reuse.commit == "c0ffee"
    end

    test "a dirty tree, an untracked project or no commit never writes", ctx do
      for git <- [
            git({:ok, " M lib/shop.ex\n"}),
            git({:ok, ""}, ""),
            git({:ok, ""}, "mix.exs\n", {:error, "no HEAD"}),
            git({:error, "not a repository"})
          ] do
        assert {:ok, %{mode: :read_write, writable?: false}} =
                 Reuse.start(request(ctx, :gate, git), ["test"])
      end
    end

    test "the inner lane only reads; release and --no-cache use no cache", ctx do
      clean = git({:ok, ""})

      assert {:ok, %{mode: :read, writable?: false}} =
               Reuse.start(request(ctx, :inner, clean), ["test"])

      assert {:ok, %{mode: :off, writable?: false}} =
               Reuse.start(request(ctx, :release, clean), ["test"])

      assert {:ok, %{mode: :off}} =
               Reuse.start(request(ctx, :gate, clean, cache: false), ["test"])
    end

    test "a malformed triage file stops the run with a config error", ctx do
      write!(ctx.root, ".juggernaut.triage.json", "{")

      assert {:error, %{type: :config}} =
               Reuse.start(request(ctx, :gate, git({:ok, ""})), ["test"])
    end
  end

  describe "triage/3" do
    test "an applying claim makes its mutant equivalent and takes it out of the run", ctx do
      %{killed: killed, survived: survived} = mutants()
      {hash, _cache} = Triage.function_hash(ctx.root, survived)
      triage = Triage.claim(%Triage{}, survived, hash, "returns its input", "holsee", "now")
      {:ok, reuse} = Reuse.start(request(ctx, :gate, git({:ok, ""})), ["test"])

      {results, live, reuse} =
        Reuse.triage(%{reuse | triage: triage}, [killed, survived], ctx.root)

      assert [%{status: :equivalent, mutant_id: id}] = results
      assert id == survived.id
      assert live == [killed]
      assert [%{"state" => "applies", "id" => ^id}] = reuse.claims
    end

    test "without claims nothing changes", ctx do
      {:ok, reuse} = Reuse.start(request(ctx, :gate, git({:ok, ""})), ["test"])
      %{killed: killed} = mutants()
      assert {[], [^killed], ^reuse} = Reuse.triage(reuse, [killed], ctx.root)
    end
  end

  describe "lookup/3 and record/4" do
    defp reuse_ctx(ctx, store) do
      %{
        root: ctx.root,
        run_id: "20261124T110000Z-bbbb",
        store: store,
        fingerprint: ctx.config.fingerprint,
        test_paths: ["test"],
        git: fn _args, _root -> {:ok, ""} end,
        current: %{globals: "index-globals", tests: test_hashes(ctx.root)},
        inventory: inventory()
      }
    end

    defp run(results),
      do: %{Run.new(lane: :gate, scope: %{kind: :full, ref: nil, files: []}) | results: results}

    test "a run records its jobs' results, and the next run reuses them", ctx do
      store = Store.root(ctx.root)
      {:ok, _layout} = Layout.ensure(store)
      {:ok, reuse} = Reuse.start(request(ctx, :gate, git({:ok, ""})), ["test"])
      lookup = reuse_ctx(ctx, store)

      {[], jobs, reuse} = Reuse.lookup(reuse, jobs(), lookup)
      assert length(jobs) == 2

      results = results()

      ran =
        run(%{
          results.killed.mutant_id => results.killed,
          results.survived.mutant_id => results.survived
        })

      footprints = %{
        results.killed.mutant_id => killed_footprint(),
        results.survived.mutant_id => survived_footprint()
      }

      record_ctx =
        Map.merge(lookup, %{config: ctx.config, git: git({:ok, ""}), footprints: footprints})

      assert Reuse.recordable?(reuse, record_ctx)
      assert Reuse.record(reuse, ran, jobs, record_ctx) == :ok
      assert File.exists?(Layout.cache_file(store))

      {:ok, again} = Reuse.start(request(ctx, :gate, git({:ok, ""})), ["test"])
      {reused, [], _reuse} = Reuse.lookup(again, jobs(), lookup)
      assert reused |> Enum.map(& &1.status) |> Enum.sort() == [:killed, :survived]
      assert Enum.all?(reused, &(&1.reused_from == ran.id))
    end

    test "nothing is written when the tree changed during the run, or when read only", ctx do
      store = Store.root(ctx.root)
      {:ok, _layout} = Layout.ensure(store)
      lookup = reuse_ctx(ctx, store)
      results = results()
      ran = run(%{results.survived.mutant_id => results.survived})

      {:ok, reuse} = Reuse.start(request(ctx, :gate, git({:ok, ""})), ["test"])
      {[], jobs, reuse} = Reuse.lookup(reuse, jobs(), lookup)

      dirty =
        Map.merge(lookup, %{
          config: ctx.config,
          git: git({:ok, " M lib/shop.ex\n"}),
          footprints: %{}
        })

      refute Reuse.recordable?(reuse, dirty)
      assert Reuse.record(reuse, ran, jobs, dirty) == :ok

      moved =
        Map.merge(lookup, %{
          config: ctx.config,
          git: git({:ok, ""}, "mix.exs\n", {:ok, "beef\n"}),
          footprints: %{}
        })

      refute Reuse.recordable?(reuse, moved)
      assert Reuse.record(reuse, ran, jobs, moved) == :ok

      {:ok, inner} = Reuse.start(request(ctx, :inner, git({:ok, ""})), ["test"])
      {[], jobs, inner} = Reuse.lookup(inner, jobs(), lookup)
      clean = Map.merge(lookup, %{config: ctx.config, git: git({:ok, ""}), footprints: %{}})
      refute Reuse.recordable?(inner, clean)
      assert Reuse.record(inner, ran, jobs, clean) == :ok

      refute File.exists?(Layout.cache_file(store))
    end

    test "with the cache off every job runs and nothing is read", ctx do
      {:ok, reuse} = Reuse.start(request(ctx, :release, git({:ok, ""})), ["test"])
      assert {[], jobs, ^reuse} = Reuse.lookup(reuse, jobs(), %{})
      assert length(jobs) == 2
    end

    test "weakened tests since an entry's commit are surfaced and its entries not reused", ctx do
      store = Store.root(ctx.root)
      {:ok, _layout} = Layout.ensure(store)
      lookup = reuse_ctx(ctx, store)
      {:ok, reuse} = Reuse.start(request(ctx, :inner, git({:ok, ""})), ["test"])
      globals = Cache.globals(ctx.root, ctx.config.fingerprint, "index-globals", reuse.data)
      :ok = Cache.write(Layout.cache_file(store), recorded(ctx.root, globals))

      skip =
        "diff --git a/test/shop_test.exs b/test/shop_test.exs\n+++ b/test/shop_test.exs\n+  @tag :skip"

      weak_git = fn
        ["diff" | _], _root -> {:ok, skip}
        _args, _root -> {:ok, ""}
      end

      {reused, jobs, reuse} = Reuse.lookup(reuse, jobs(), %{lookup | git: weak_git})

      assert reused == [] and length(jobs) == 2

      assert reuse.weakening == [
               %{
                 "kind" => "skip_tag",
                 "file" => "test/shop_test.exs",
                 "detail" => nil,
                 "commit" => "c0ffee"
               }
             ]
    end
  end

  describe "data files (cache_inputs)" do
    defp tracked_git(tracked, tracked_status \\ "") do
      fn
        ["ls-files", "-z"], _root -> {:ok, tracked}
        ["ls-files", "--", "mix.exs"], _root -> {:ok, "mix.exs\n"}
        ["status", "--porcelain", "--untracked-files=no" | _], _root -> {:ok, tracked_status}
        ["status" | _], _root -> {:ok, ""}
        ["rev-parse" | _], _root -> {:ok, "c0ffee\n"}
        _args, _root -> {:ok, ""}
      end
    end

    test ":tracked takes every tracked file outside paths, the test paths and the triage file",
         ctx do
      tracked =
        "lib/shop.ex\0test/shop_test.exs\0data/limit.txt\0.juggernaut.triage.json\0" <>
          "personas/a.md\0libx/b.txt\0"

      request = request(ctx, :gate, tracked_git(tracked))

      assert Reuse.data_files(request, ["test"]) ==
               ["data/limit.txt", "libx/b.txt", "personas/a.md"]
    end

    test "a list of globs takes the files matching them, tracked or not", ctx do
      write!(ctx.root, "data/limit.txt", "5\n")
      write!(ctx.root, "data/notes.md", "notes\n")
      config = %{ctx.config | cache_inputs: ["data/*.txt", "none/**"]}
      request = request(ctx, :gate, tracked_git(""), config: config)
      assert Reuse.data_files(request, ["test"]) == ["data/limit.txt"]
    end

    test "a changed tracked file outside the code keeps a gate run from writing the cache",
         ctx do
      assert {:ok, %{writable?: true}} =
               Reuse.start(request(ctx, :gate, tracked_git("data/limit.txt\0")), ["test"])

      dirty = tracked_git("data/limit.txt\0", " M data/limit.txt\n")
      assert {:ok, %{writable?: false}} = Reuse.start(request(ctx, :gate, dirty), ["test"])

      config = %{ctx.config | cache_inputs: ["data/*.txt"]}

      globbed = fn
        ["status", "--porcelain", "--", ":(glob)data/*.txt"], _root ->
          {:ok, " M data/limit.txt\n"}

        args, root ->
          tracked_git("").(args, root)
      end

      assert {:ok, %{writable?: false}} =
               Reuse.start(request(ctx, :gate, globbed, config: config), ["test"])
    end

    test "a changed data file brings down every recorded result", ctx do
      write!(ctx.root, "data/limit.txt", "5\n")
      git = tracked_git("data/limit.txt\0")
      store = Store.root(ctx.root)
      {:ok, _layout} = Layout.ensure(store)
      lookup = %{reuse_ctx(ctx, store) | git: git}

      {:ok, reuse} = Reuse.start(request(ctx, :gate, git), ["test"])
      {[], jobs, reuse} = Reuse.lookup(reuse, jobs(), lookup)
      results = results()

      ran =
        run(%{
          results.killed.mutant_id => results.killed,
          results.survived.mutant_id => results.survived
        })

      footprints = %{
        results.killed.mutant_id => killed_footprint(),
        results.survived.mutant_id => survived_footprint()
      }

      record_ctx = Map.merge(lookup, %{config: ctx.config, footprints: footprints})
      assert Reuse.record(reuse, ran, jobs, record_ctx) == :ok

      {:ok, same} = Reuse.start(request(ctx, :gate, git), ["test"])
      assert {[_, _], [], _reuse} = Reuse.lookup(same, jobs(), lookup)

      write!(ctx.root, "data/limit.txt", "10\n")
      {:ok, changed} = Reuse.start(request(ctx, :gate, git), ["test"])
      assert {[], [_, _], _reuse} = Reuse.lookup(changed, jobs(), lookup)
    end
  end
end
