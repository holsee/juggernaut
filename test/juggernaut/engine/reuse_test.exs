defmodule Juggernaut.Engine.ReuseTest do
  use Juggernaut.UnitCase, async: true

  import Juggernaut.CacheHelpers

  alias Juggernaut.Cache
  alias Juggernaut.Cache.CompileInputs
  alias Juggernaut.Cache.Footprint
  alias Juggernaut.Cache.Inputs
  alias Juggernaut.Config
  alias Juggernaut.Engine.Checkout
  alias Juggernaut.Engine.Reuse
  alias Juggernaut.Error
  alias Juggernaut.Run
  alias Juggernaut.Store
  alias Juggernaut.Store.Layout
  alias Juggernaut.Telemetry
  alias Juggernaut.Triage

  setup do
    root = project!()
    on_exit(fn -> File.rm_rf!(root) end)
    {:ok, config} = Config.load(root, %{})
    %{root: root, config: config}
  end

  # Whether the tests run as root, for whom a mode denies no read.
  defp root?, do: match?({"0\n", 0}, System.cmd("id", ["-u"]))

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

    test "a run that may not write the cache says why", ctx do
      reason = fn request ->
        {:ok, reuse} = Reuse.start(request, ["test"])

        if reuse.unwritable,
          do:
            assert(
              Reuse.skipped(reuse) == %{written: false, entries: 0, reason: reuse.unwritable}
            )

        reuse.unwritable
      end

      started = "the tree was not clean when the run started: "
      dirty = git({:ok, " M lib/shop.ex
?? lib/new.ex
R  lib/a.ex -> lib/b.ex
 M c
"})

      assert reason.(request(ctx, :gate, dirty)) ==
               started <> "uncommitted changes in lib/shop.ex, lib/new.ex, lib/b.ex and 1 more"

      assert reason.(request(ctx, :gate, git({:ok, ""}, ""))) ==
               started <> "mix.exs is not tracked by git"

      assert reason.(request(ctx, :gate, git({:ok, ""}, "mix.exs
", {:error, "no HEAD"}))) ==
               started <> "there is no commit to record the results at"

      assert reason.(request(ctx, :gate, git({:error, "fatal: not a git repository
more"}))) ==
               started <> "git status failed: fatal: not a git repository"

      clean = git({:ok, ""})
      assert reason.(request(ctx, :gate, clean)) == nil
      {:ok, clean_reuse} = Reuse.start(request(ctx, :gate, clean), ["test"])
      assert Reuse.skipped(clean_reuse).reason =~ "no mutant job ran"
      assert reason.(request(ctx, :inner, clean)) == "the inner lane only reads the cache"

      assert reason.(request(ctx, :release, clean)) ==
               "the release lane neither reads nor writes the cache"

      assert reason.(request(ctx, :gate, clean, cache: false)) == "--no-cache"
      config = %{ctx.config | cache: false}

      assert reason.(request(ctx, :gate, clean, config: config)) ==
               "cache: false in .juggernaut.exs"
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
        inventory: inventory(),
        compile_inputs: fn -> {:ok, CompileInputs.new(%{}, %{})} end
      }
    end

    defp run(results),
      do: %{Run.new(lane: :gate, scope: %{kind: :full, ref: nil, files: []}) | results: results}

    test "a run records its jobs' results, and the next run reuses them", ctx do
      store = Store.root(ctx.root)
      {:ok, _layout} = Layout.ensure(store)
      {:ok, reuse} = Reuse.start(request(ctx, :gate, git({:ok, ""})), ["test"])
      lookup = reuse_ctx(ctx, store)
      handler = "reuse-#{System.unique_integer([:positive])}"
      :ok = Telemetry.attach_forwarder(handler, self())
      on_exit(fn -> Telemetry.detach(handler) end)

      {[], jobs, reuse} = Reuse.lookup(reuse, jobs(), lookup)
      assert length(jobs) == 2

      # The lookup event carries the documented measurements, not the miss reasons.
      assert_received {:juggernaut_telemetry, [:juggernaut, :cache, :lookup], measurements,
                       %{run_id: "20261124T110000Z-bbbb"}}

      assert measurements == %{hits: 0, misses: 2, recorded_ms: 0}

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

      assert Reuse.record(reuse, ran, jobs, record_ctx) ==
               {:ok, %{written: true, entries: 2, reason: nil}}

      # Nothing new to write the second time.
      assert {:ok, %{written: false, entries: 0, reason: "no new result to record"}} =
               Reuse.record(reuse, run(%{}), jobs, record_ctx)

      assert File.exists?(Layout.cache_file(store))

      {:ok, again} = Reuse.start(request(ctx, :gate, git({:ok, ""})), ["test"])
      {reused, [], _reuse} = Reuse.lookup(again, jobs(), lookup)
      assert reused |> Enum.map(& &1.status) |> Enum.sort() == [:killed, :survived]
      assert Enum.all?(reused, &(&1.reused_from == ran.id))
    end

    # HOL-610, round 2: a GenServer's `init/1` or a closure made as the app starts runs in no
    # job, yet decides what every job sees.
    test "every result rests on the code that ran as the workers started", ctx do
      store = Store.root(ctx.root)
      {:ok, _layout} = Layout.ensure(store)
      boot = "defmodule Boot do\n  def init, do: 5\n  def other, do: 1\nend\n"
      write!(ctx.root, "lib/boot.ex", boot)
      lookup = reuse_ctx(ctx, store)
      results = results()

      all = %{
        results.killed.mutant_id => results.killed,
        results.survived.mutant_id => results.survived
      }

      footprints = %{
        results.killed.mutant_id => killed_footprint(),
        results.survived.mutant_id => survived_footprint()
      }

      record_ctx = fn started ->
        Map.merge(lookup, %{
          config: ctx.config,
          git: git({:ok, ""}),
          footprints: footprints,
          boot: started
        })
      end

      started = [{"lib/boot.ex", Boot, :init, 0}]

      looked_up = fn ->
        {:ok, reuse} = Reuse.start(request(ctx, :gate, git({:ok, ""})), ["test"])
        Reuse.lookup(reuse, jobs(), lookup)
      end

      {[], jobs, reuse} = looked_up.()

      assert {:ok, %{written: true, entries: 2}} =
               Reuse.record(reuse, run(all), jobs, record_ctx.(started))

      assert {[_, _], [], _reuse} = looked_up.()

      # Code of the file that did not run at the start keeps the results.
      write!(ctx.root, "lib/boot.ex", String.replace(boot, "do: 1", "do: 2"))
      assert {[_, _], [], _reuse} = looked_up.()

      # An edit to what ran drops every result, with the reason.
      write!(ctx.root, "lib/boot.ex", String.replace(boot, "do: 5", "do: 10"))
      assert {[], [_, _] = jobs, reuse} = looked_up.()

      assert reuse.miss.globals ==
               "the code that ran as the workers started changed: lib/boot.ex"

      # Once recorded again, only what the new start measured is reused: no result of the
      # old start comes back.
      killed = %{results.killed.mutant_id => results.killed}

      assert {:ok, %{written: true, entries: 1}} =
               Reuse.record(reuse, run(killed), jobs, record_ctx.(started))

      assert {[%{status: :killed}], [_], _reuse} = looked_up.()

      # A start that could not be measured writes nothing.
      {[_], jobs, reuse} = looked_up.()

      assert Reuse.record(reuse, run(all), jobs, record_ctx.(:incomplete)) ==
               {:ok,
                %{
                  written: false,
                  entries: 0,
                  reason: "the code that ran as the workers started could not be measured"
                }}
    end

    # HOL-610, round 3: a value compiled into the code that ran at the start, and a function
    # `@on_load` runs as its module loads, before any counting.
    test "the start's record rests on its compile-time inputs and on what @on_load runs", ctx do
      store = Store.root(ctx.root)
      {:ok, _layout} = Layout.ensure(store)
      boot = "defmodule Boot do\n  @limit Limits.initial()\n  def init, do: @limit\nend\n"
      write!(ctx.root, "lib/boot.ex", boot)
      write!(ctx.root, "lib/limits.ex", "defmodule Limits do\n  def initial, do: 5\nend\n")

      write!(
        ctx.root,
        "lib/table.ex",
        "defmodule Table do\n  @on_load :load\n  def load, do: :ok\nend\n"
      )

      compile = CompileInputs.new(%{"lib/boot.ex" => %{"lib/limits.ex" => "compile"}}, %{})
      lookup = reuse_ctx(ctx, store)
      results = results()

      all = %{
        results.killed.mutant_id => results.killed,
        results.survived.mutant_id => results.survived
      }

      record_ctx =
        Map.merge(lookup, %{
          config: ctx.config,
          git: git({:ok, ""}),
          footprints: %{
            results.killed.mutant_id => killed_footprint(),
            results.survived.mutant_id => survived_footprint()
          },
          boot: [{"lib/boot.ex", Boot, :init, 0}],
          compile_inputs: fn -> {:ok, compile} end
        })

      looked_up = fn ->
        {:ok, reuse} = Reuse.start(request(ctx, :gate, git({:ok, ""})), ["test"])
        Reuse.lookup(reuse, jobs(), lookup)
      end

      {[], jobs, reuse} = looked_up.()
      assert {:ok, %{written: true, entries: 2}} = Reuse.record(reuse, run(all), jobs, record_ctx)
      assert {[_, _], [], _reuse} = looked_up.()

      for {file, from, to} <- [
            {"lib/limits.ex", "do: 5", "do: 10"},
            {"lib/table.ex", ":ok", ":loaded"}
          ] do
        before = File.read!(Path.join(ctx.root, file))
        write!(ctx.root, file, String.replace(before, from, to))
        assert {[], [_, _], reuse} = looked_up.()
        assert reuse.miss.globals == "the code that ran as the workers started changed: " <> file
        write!(ctx.root, file, before)
      end

      assert {[_, _], [], _reuse} = looked_up.()
    end

    # HOL-610, round 3: a test file's module body runs as the file loads, before any job.
    # A new one, or new code in one, may change what every job sees, yet when the cache
    # answers every job no worker starts to count it.
    test "every result rests on the code the test files run as they load", ctx do
      store = Store.root(ctx.root)
      {:ok, _layout} = Layout.ensure(store)
      lookup = reuse_ctx(ctx, store)
      results = results()

      record_ctx =
        Map.merge(lookup, %{
          config: ctx.config,
          git: git({:ok, ""}),
          footprints: %{
            results.killed.mutant_id => killed_footprint(),
            results.survived.mutant_id => survived_footprint()
          }
        })

      looked_up = fn ->
        {:ok, reuse} = Reuse.start(request(ctx, :gate, git({:ok, ""})), ["test"])
        Reuse.lookup(reuse, jobs(), lookup)
      end

      {[], jobs, reuse} = looked_up.()

      all = %{
        results.killed.mutant_id => results.killed,
        results.survived.mutant_id => results.survived
      }

      assert {:ok, %{written: true, entries: 2}} = Reuse.record(reuse, run(all), jobs, record_ctx)
      assert {[_, _], [], _reuse} = looked_up.()

      file = "test/other_test.exs"
      before = File.read!(Path.join(ctx.root, file))

      write!(
        ctx.root,
        file,
        String.replace(before, "use ExUnit.Case", "use ExUnit.Case\n  Setup.wide!()")
      )

      assert {[], [_, _], reuse} = looked_up.()
      assert reuse.miss.globals == "what the test files run as they load changed: " <> file

      write!(ctx.root, file, before)
      assert {[_, _], [], _reuse} = looked_up.()
    end

    # HOL-610, round 7d, rule E: what load code reads runs before any job too. The files a
    # test file's load code names, a document named only as a string and a root *.md
    # included, are inputs of every result.
    test "every result rests on the files the load code of a test file names", ctx do
      store = Store.root(ctx.root)
      {:ok, _layout} = Layout.ensure(store)
      lookup = reuse_ctx(ctx, store)
      results = results()

      record_ctx =
        Map.merge(lookup, %{
          config: ctx.config,
          git: git({:ok, ""}),
          footprints: %{
            results.killed.mutant_id => killed_footprint(),
            results.survived.mutant_id => survived_footprint()
          }
        })

      looked_up = fn ->
        {:ok, reuse} = Reuse.start(request(ctx, :gate, git({:ok, ""})), ["test"])
        Reuse.lookup(reuse, jobs(), lookup)
      end

      file = "test/other_test.exs"
      before = File.read!(Path.join(ctx.root, file))

      reads =
        ~s|use ExUnit.Case\n  Setup.put(File.read!("docs/limit.txt"), File.read!("LIMIT.md"))\n| <>
          ~s|  Setup.put(File.read!(Path.join(__DIR__, "data/limit.txt")), File.ls!("test/data"))| <>
          ~s|\n  Setup.put(Path.expand("..", __DIR__), File.ls!(""), File.ls!(".."))|

      write!(ctx.root, file, String.replace(before, "use ExUnit.Case", reads))
      write!(ctx.root, "docs/limit.txt", "5\n")
      write!(ctx.root, "LIMIT.md", "5\n")
      write!(ctx.root, "test/data/limit.txt", "5\n")

      {[], jobs, reuse} = looked_up.()

      all = %{
        results.killed.mutant_id => results.killed,
        results.survived.mutant_id => results.survived
      }

      assert {:ok, %{written: true, entries: 2}} = Reuse.record(reuse, run(all), jobs, record_ctx)
      assert {[_, _], [], _reuse} = looked_up.()

      for named <- ["docs/limit.txt", "LIMIT.md", "test/data/limit.txt"] do
        write!(ctx.root, named, "10\n")
        assert {^named, {[], [_, _], reuse}} = {named, looked_up.()}
        assert reuse.miss.globals == "what the test files run as they load changed: " <> named
        write!(ctx.root, named, "5\n")
        assert {^named, {[_, _], [], _reuse}} = {named, looked_up.()}
      end

      # A named directory rests on the names in it.
      write!(ctx.root, "test/data/more.txt", "1\n")
      assert {[], [_, _], _reuse} = looked_up.()
      File.rm!(Path.join(ctx.root, "test/data/more.txt"))
      assert {[_, _], [], _reuse} = looked_up.()

      # Round 7e: no directory outside the project, nor its root, whose names change as work
      # goes on: a file added there drops nothing.
      sibling = Path.join(Path.dirname(ctx.root), "sib-#{System.unique_integer([:positive])}.txt")
      write!(ctx.root, "erl_crash.dump", "=erl_crash_dump\n")
      File.write!(sibling, "1\n")
      on_exit(fn -> File.rm(sibling) end)
      assert {[_, _], [], _reuse} = looked_up.()

      # Round 7e follow-up: a named file or directory the user cannot read is no crash; a
      # change in whether it can be read is a miss that names it. Root reads anything.
      unless root?() do
        for {named, mode} <- [{"test/data/limit.txt", 0o200}, {"test/data", 0o300}] do
          path = Path.join(ctx.root, named)
          before = rem(File.stat!(path).mode, 0o10000)
          File.chmod!(path, mode)
          on_exit(fn -> File.chmod(path, before) end)
          assert {^named, {[], [_, _], reuse}} = {named, looked_up.()}
          assert reuse.miss.globals == "what the test files run as they load changed: " <> named
          File.chmod!(path, before)
          assert {^named, {[_, _], [], _reuse}} = {named, looked_up.()}
        end
      end
    end

    # HOL-610, round 3: a run whose workers ran other code as they started writes under new
    # globals, alone; the next run says why the older results are gone.
    test "a write under another start carries no earlier result, and the next run says so",
         ctx do
      store = Store.root(ctx.root)
      {:ok, _layout} = Layout.ensure(store)

      write!(
        ctx.root,
        "lib/boot.ex",
        "defmodule Boot do\n  def init, do: 5\n  def other, do: 1\nend\n"
      )

      lookup = reuse_ctx(ctx, store)
      results = results()

      record_ctx = fn started ->
        Map.merge(lookup, %{
          config: ctx.config,
          git: git({:ok, ""}),
          footprints: %{
            results.killed.mutant_id => killed_footprint(),
            results.survived.mutant_id => survived_footprint()
          },
          boot: started
        })
      end

      looked_up = fn ->
        {:ok, reuse} = Reuse.start(request(ctx, :gate, git({:ok, ""})), ["test"])
        Reuse.lookup(reuse, jobs(), lookup)
      end

      {[], jobs, reuse} = looked_up.()
      killed = %{results.killed.mutant_id => results.killed}
      first = [{"lib/boot.ex", Boot, :init, 0}]

      assert {:ok, %{written: true, entries: 1}} =
               Reuse.record(reuse, run(killed), jobs, record_ctx.(first))

      # The cache it looks up still holds the killed result; this start ran other code.
      {[%{status: :killed}], [_] = jobs, reuse} = looked_up.()
      assert reuse.miss.globals == nil
      survived = %{results.survived.mutant_id => results.survived}
      other = [{"lib/boot.ex", Boot, :other, 0}]

      assert {:ok, %{written: true, entries: 1}} =
               Reuse.record(reuse, run(survived), jobs, record_ctx.(other))

      assert {[%{status: :survived}], [_], reuse} = looked_up.()

      assert reuse.miss.globals ==
               "the last run that wrote the cache started it over, without the results " <>
                 "before it: the code that ran as the workers started changed: lib/boot.ex"

      # HOL-610, round 4: a run that every job of hits missed nothing, so names no reason.
      {:ok, again} = Reuse.start(request(ctx, :gate, git({:ok, ""})), ["test"])
      hit = Enum.filter(jobs(), &(&1.mutant.id == results.survived.mutant_id))
      assert {[%{status: :survived}], [], again} = Reuse.lookup(again, hit, lookup)
      assert again.miss.globals == nil
    end

    # HOL-183: the compile-time inputs come from a subprocess in the sandbox, so they are
    # read only when there is a result to record, and a run that cannot read them writes
    # nothing rather than entries that would miss a change to them.
    test "the compile-time inputs are read only to record, and without them nothing is written",
         ctx do
      store = Store.root(ctx.root)
      {:ok, _layout} = Layout.ensure(store)
      {:ok, reuse} = Reuse.start(request(ctx, :gate, git({:ok, ""})), ["test"])
      test = self()

      read = fn answer ->
        fn ->
          send(test, :read)
          answer
        end
      end

      lookup = reuse_ctx(ctx, store)
      {[], jobs, reuse} = Reuse.lookup(reuse, jobs(), lookup)
      results = results()
      ran = run(%{results.killed.mutant_id => results.killed})
      footprints = %{results.killed.mutant_id => killed_footprint()}

      record_ctx = fn answer ->
        Map.merge(lookup, %{
          config: ctx.config,
          git: git({:ok, ""}),
          footprints: footprints,
          compile_inputs: read.(answer)
        })
      end

      failed = record_ctx.({:error, "xref raised"})

      assert Reuse.record(reuse, run(%{}), [], failed) ==
               {:ok, %{written: false, entries: 0, reason: "no new result to record"}}

      refute_received :read

      # Jobs the run has no result for are no items either.
      assert Reuse.record(reuse, run(%{}), jobs, failed) ==
               {:ok, %{written: false, entries: 0, reason: "no new result to record"}}

      refute_received :read

      assert Reuse.record(reuse, ran, jobs, failed) ==
               {:ok,
                %{
                  written: false,
                  entries: 0,
                  reason: "the compile-time inputs could not be read: xref raised"
                }}

      assert_received :read
      refute File.exists?(Layout.cache_file(store))

      graph = CompileInputs.new(%{"lib/shop.ex" => %{"lib/limit.ex" => "compile"}}, %{})
      write!(ctx.root, "lib/limit.ex", "defmodule Limit do\nend\n")

      assert {:ok, %{written: true, entries: 1}} =
               Reuse.record(reuse, ran, jobs, record_ctx.({:ok, graph}))

      write!(ctx.root, "lib/limit.ex", "defmodule Limit do\n  def max, do: 5\nend\n")
      {:ok, again} = Reuse.start(request(ctx, :gate, git({:ok, ""})), ["test"])
      assert {[], [_, _], again} = Reuse.lookup(again, jobs(), lookup)
      assert again.miss.mutants == %{code: 1, new: 1}
    end

    test "results that give no entry write nothing; a lane that controls records only controlled kills",
         ctx do
      store = Store.root(ctx.root)
      {:ok, _layout} = Layout.ensure(store)
      {:ok, reuse} = Reuse.start(request(ctx, :gate, git({:ok, ""})), ["test"])
      lookup = reuse_ctx(ctx, store)
      {[], jobs, reuse} = Reuse.lookup(reuse, jobs(), lookup)
      results = results()
      id = results.killed.mutant_id

      record_ctx =
        Map.merge(lookup, %{
          config: ctx.config,
          git: git({:ok, ""}),
          footprints: %{id => killed_footprint()}
        })

      none = {:ok, %{written: false, entries: 0, reason: "no new result to record"}}

      # A job that was not traced has no footprint, so no entry.
      untraced = %{record_ctx | footprints: %{}}
      assert Reuse.record(reuse, run(%{id => results.killed}), jobs, untraced) == none

      # The gate lane controls its kills: one without a control is not recorded ...
      uncontrolled = %{results.killed | control: nil}
      assert Reuse.record(reuse, run(%{id => uncontrolled}), jobs, record_ctx) == none

      # ... where in a lane that does not control, it is.
      inner = %{
        Run.new(lane: :inner, scope: %{kind: :full, ref: nil, files: []})
        | results: %{id => uncontrolled}
      }

      assert {:ok, %{written: true, entries: 1}} = Reuse.record(reuse, inner, jobs, record_ctx)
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

      assert Reuse.record(reuse, ran, jobs, dirty) ==
               {:ok,
                %{
                  written: false,
                  entries: 0,
                  reason: "the tree changed during the run: uncommitted changes in lib/shop.ex"
                }}

      moved =
        Map.merge(lookup, %{
          config: ctx.config,
          git: git({:ok, ""}, "mix.exs\n", {:ok, "beef\n"}),
          footprints: %{}
        })

      refute Reuse.recordable?(reuse, moved)

      assert {:ok, %{written: false, reason: "HEAD moved during the run"}} =
               Reuse.record(reuse, ran, jobs, moved)

      {:ok, inner} = Reuse.start(request(ctx, :inner, git({:ok, ""})), ["test"])
      {[], jobs, inner} = Reuse.lookup(inner, jobs(), lookup)
      clean = Map.merge(lookup, %{config: ctx.config, git: git({:ok, ""}), footprints: %{}})
      refute Reuse.recordable?(inner, clean)

      assert {:ok, %{written: false, reason: "the inner lane only reads the cache"}} =
               Reuse.record(inner, ran, jobs, clean)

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
        # The project is the top of its repository.
        ["rev-parse", "--show-cdup"], _root -> {:ok, "\n"}
        ["rev-parse" | _], _root -> {:ok, "c0ffee\n"}
        _args, _root -> {:ok, ""}
      end
    end

    test "files under paths that are not compiled sources are data files (HOL-173)", ctx do
      # A data file read at run time, an EEx template (`@external_resource`) and an `.exs`
      # file read with `Code.eval_file` are in no function's hash, so they rest on the data
      # files; the test paths keep their rule.
      tracked =
        "lib/shop.ex\0lib/shop/seeds.exs\0lib/limit.txt\0lib/templates/page.html.eex\0" <>
          "lib/shop/card.html.heex\0test/fixture.txt\0test/shop_test.exs\0data/a.txt\0"

      data = [
        "data/a.txt",
        "lib/limit.txt",
        "lib/shop/card.html.heex",
        "lib/shop/seeds.exs",
        "lib/templates/page.html.eex"
      ]

      assert Reuse.data_files(request(ctx, :gate, tracked_git(tracked)), ["test"]) == data

      config = %{ctx.config | cache_inputs: :all_tracked}
      request = request(ctx, :gate, tracked_git(tracked), config: config)
      assert Reuse.data_files(request, ["test"]) == data
    end

    test "paths and test paths written with a trailing slash name the same files", ctx do
      tracked = "lib/shop.ex\0lib/limit.txt\0test/fixture.txt\0data/a.txt\0"
      config = %{ctx.config | paths: ["lib/"]}
      request = request(ctx, :gate, tracked_git(tracked), config: config)
      assert Reuse.data_files(request, ["test/"]) == ["data/a.txt", "lib/limit.txt"]
    end

    test "the data files are hashed only when the run uses the cache", ctx do
      write!(ctx.root, "data/limit.txt", "5\n")
      git = tracked_git("data/limit.txt\0")

      # A request that does not say is a run with the cache, as the lane allows.
      request = Map.delete(request(ctx, :gate, git), :cache)

      assert {:ok, %{mode: :read_write, data_hashes: [_] = hashes, data: data}} =
               Reuse.start(request, ["test"])

      assert data == Cache.digest(hashes)

      assert {:ok, %{mode: :off, data_hashes: [], data: nil}} =
               Reuse.start(request(ctx, :release, git), ["test"])
    end

    test "a change to a template under paths brings down every recorded result (HOL-173)",
         ctx do
      write!(ctx.root, "lib/templates/page.html.eex", "<%= @n %>\n")
      git = tracked_git("lib/shop.ex\0lib/templates/page.html.eex\0")
      {:ok, before} = Reuse.start(request(ctx, :gate, git), ["test"])

      write!(ctx.root, "lib/templates/page.html.eex", "<%= @n + 1 %>\n")
      {:ok, changed} = Reuse.start(request(ctx, :gate, git), ["test"])

      assert [{"lib/templates/page.html.eex", _sha}] = changed.data_hashes
      assert changed.data != before.data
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

    test ":tracked leaves out root Markdown, docs/ and .github/; :all_tracked keeps them", ctx do
      tracked =
        "README.md CHANGELOG.md docs/DESIGN.md docs/img.png .github/workflows/ci.yml " <>
          "personas/a.md data/limit.txt docsx/a.txt README.md.txt "

      assert Reuse.data_files(request(ctx, :gate, tracked_git(tracked)), ["test"]) ==
               ["README.md.txt", "data/limit.txt", "docsx/a.txt", "personas/a.md"]

      config = %{ctx.config | cache_inputs: :all_tracked}
      request = request(ctx, :gate, tracked_git(tracked), config: config)
      assert length(Reuse.data_files(request, ["test"])) == 9
    end

    test ":tracked asks git for the status of tracked files outside the documentation", ctx do
      parent = self()

      git = fn args, root ->
        send(parent, {:git, args})
        tracked_git("").(args, root)
      end

      Reuse.start(request(ctx, :gate, git), ["test"])

      assert_received {:git,
                       [
                         "status",
                         "--porcelain",
                         "--untracked-files=no",
                         "--",
                         ".",
                         ":(exclude,glob)*.md",
                         ":(exclude)docs",
                         ":(exclude).github"
                       ]}

      config = %{ctx.config | cache_inputs: :all_tracked}
      Reuse.start(request(ctx, :gate, git, config: config), ["test"])
      assert_received {:git, ["status", "--porcelain", "--untracked-files=no", "--", "."]}
    end

    # HOL-140: a project's test reads the root STANDARDS.md at run time, and
    # :tracked left it out, so a commit that changed only it reused every result. Review
    # C-4: such a document is an input of the results resting on the file that names it
    # (`Juggernaut.Cache.entries/2`); only one a file no result is scoped to names (a test
    # helper, test support) is a data file of every result.
    test "a doc a test or the code names as a string is an input under :tracked (HOL-140)",
         ctx do
      write!(ctx.root, "test/gates/canary_test.exs", ~s|File.read!("STANDARDS.md")\n|)

      write!(
        ctx.root,
        "lib/guide.ex",
        ~s|def text, do: File.read!(Path.join(@root, "docs/guide.md"))\n|
      )

      write!(ctx.root, "lib/notes.ex", ~s|# See README.md and "docs/other" for more.\n|)
      write!(ctx.root, "data/seed.json", ~s|{"doc": "HISTORY.md"}\n|)
      write!(ctx.root, "test/gates/root_test.exs", ~s|File.read!(@root <> "/CONTRIBUTING.md")\n|)
      write!(ctx.root, "test/support/rules.ex", ~s|@rules "RULES.md"\n|)
      write!(ctx.root, "lib/data.json", ~s|{"see": "docs/data.md"}\n|)

      tracked =
        "STANDARDS.md\0README.md\0CHANGELOG.md\0docs/guide.md\0docs/other.md\0" <>
          ".github/ci.yml\0lib/guide.ex\0lib/notes.ex\0test/gates/canary_test.exs\0" <>
          "data/seed.json\0CONTRIBUTING.md\0test/gates/root_test.exs\0" <>
          "test/gates/missing_test.exs\0RULES.md\0test/support/rules.ex\0" <>
          "docs/data.md\0lib/data.json\0"

      request = request(ctx, :gate, tracked_git(tracked))

      # A doc code names is an input of every result: code may read it where no footprint
      # sees it, as an application's start/2 does (review R2-2). A doc a test names is an
      # input of the results whose jobs ran that test only.
      assert Reuse.data_files(request, ["test"]) ==
               ["RULES.md", "data/seed.json", "docs/data.md", "docs/guide.md", "lib/data.json"]

      named = ["CONTRIBUTING.md", "RULES.md", "STANDARDS.md", "docs/data.md", "docs/guide.md"]
      assert Reuse.named_docs(request, ["test"]) == named

      assert Reuse.cache_inputs(request, ["test"]).files ==
               Enum.sort(named ++ ["data/seed.json", "lib/data.json"])

      # A change to one the tests name is no change to every result, but the sandbox
      # compiles again: code may read it while it compiles.
      write!(ctx.root, "STANDARDS.md", "one\n")
      {:ok, before} = Reuse.start(request, ["test"])
      assert before.docs == named
      write!(ctx.root, "STANDARDS.md", "two\n")
      {:ok, changed} = Reuse.start(request, ["test"])
      assert changed.data == before.data
      refute changed.build_key == before.build_key

      write!(ctx.root, "RULES.md", "two\n")
      {:ok, global} = Reuse.start(request, ["test"])
      refute global.data == changed.data

      # Not under :all_tracked, where every document is a data file already.
      config = %{ctx.config | cache_inputs: :all_tracked}
      all = request(ctx, :gate, tracked_git(tracked), config: config)
      assert Reuse.named_docs(all, ["test"]) == []
    end

    test "an uncommitted change to a doc the tests name keeps a gate run from writing (HOL-140)",
         ctx do
      # Named twice, it is listed once.
      write!(
        ctx.root,
        "test/gates/canary_test.exs",
        ~s|File.read!("STANDARDS.md") <> File.read!("STANDARDS.md")\n|
      )

      tracked = "STANDARDS.md\0README.md\0test/gates/canary_test.exs\0"
      parent = self()

      git = fn status ->
        fn
          [
            "status",
            "--porcelain",
            "--untracked-files=no",
            "--",
            ":(glob)*.md",
            "docs",
            ".github"
          ],
          _root ->
            status

          ["ls-files", "-z", "--", "lib", "test"], _root ->
            send(parent, :listed)
            {:ok, "test/gates/canary_test.exs\0"}

          args, root ->
            tracked_git(tracked).(args, root)
        end
      end

      # The sources are listed only when a doc changed.
      assert {:ok, %{writable?: true}} =
               Reuse.start(request(ctx, :gate, git.({:ok, ""})), ["test"])

      refute_received :listed

      assert {:ok, %{writable?: true}} =
               Reuse.start(request(ctx, :gate, git.({:ok, " M README.md\n"})), ["test"])

      assert_received :listed

      assert {:ok, %{writable?: false, unwritable: reason}} =
               Reuse.start(request(ctx, :gate, git.({:ok, " M STANDARDS.md\n"})), ["test"])

      assert reason ==
               "the tree was not clean when the run started: uncommitted changes in STANDARDS.md"

      assert {:ok, %{writable?: false, unwritable: failed}} =
               Reuse.start(request(ctx, :gate, git.({:error, "fatal: boom\nmore"})), ["test"])

      assert failed ==
               "the tree was not clean when the run started: git status failed: fatal: boom"

      config = %{ctx.config | cache_inputs: ["data/*"]}
      request = request(ctx, :gate, git.({:ok, " M STANDARDS.md\n"}), config: config)
      assert {:ok, %{writable?: true}} = Reuse.start(request, ["test"])
    end

    # Review C-4: a doc a test names is an input of the results resting on that test only.
    test "a recorded result rests on the docs its test files name, the others do not", ctx do
      # Read in a test: read by load code, it would be an input of every result (rule E).
      write!(
        ctx.root,
        "test/shop_test.exs",
        ~s|defmodule ShopTest do\n  use ExUnit.Case\n  test "t", do: File.read!("STANDARDS.md")\nend\n|
      )

      write!(ctx.root, "test/other_test.exs", "# no document\n")
      write!(ctx.root, "STANDARDS.md", "one\n")
      git = tracked_git("STANDARDS.md\0test/shop_test.exs\0test/other_test.exs\0")
      store = Store.root(ctx.root)
      {:ok, _layout} = Layout.ensure(store)
      lookup = %{reuse_ctx(ctx, store) | git: git}

      {:ok, reuse} = Reuse.start(request(ctx, :gate, git), ["test"])
      assert reuse.docs == ["STANDARDS.md"]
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
      assert {:ok, %{written: true, entries: 2}} = Reuse.record(reuse, ran, jobs, record_ctx)

      write!(ctx.root, "STANDARDS.md", "two\n")
      {:ok, again} = Reuse.start(request(ctx, :gate, git), ["test"])
      assert {[reused], [_missed], again} = Reuse.lookup(again, jobs(), lookup)
      assert reused.status == :survived
      assert again.miss.globals == nil
    end

    # Review C-1, C-6: the sandbox compiles again whole when what code may read while it
    # compiles changes, in every mode, so a result is never decided on stale code.
    test "the build key rests on the data files, the cache_env values and config/, in any mode",
         ctx do
      write!(ctx.root, "data/limit.txt", "5\n")
      write!(ctx.root, "config/config.exs", "import Config\n")
      config = %{ctx.config | cache_inputs: ["data/*.txt"], cache_env: ["JG_LIMIT"]}
      git = tracked_git("")

      key = fn lane, env ->
        {:ok, reuse} = Reuse.start(request(ctx, lane, git, config: config, env: env), ["test"])
        reuse.build_key
      end

      base = key.(:gate, %{"JG_LIMIT" => "5"})
      assert base =~ ~r/\A[0-9a-f]{64}\z/
      assert key.(:release, %{"JG_LIMIT" => "5"}) == base
      assert key.(:inner, %{"JG_LIMIT" => "5", "OTHER" => "1"}) == base
      refute key.(:gate, %{"JG_LIMIT" => "10"}) == base
      refute key.(:release, %{}) == base

      write!(ctx.root, "data/limit.txt", "10\n")
      data = key.(:gate, %{"JG_LIMIT" => "5"})
      refute data == base

      write!(ctx.root, "config/config.exs", "import Config\nconfig :p, limit: 10\n")
      config_only = key.(:gate, %{"JG_LIMIT" => "5"})
      refute config_only == data

      write!(ctx.root, "config/.secret.exs", "x\n")
      refute key.(:gate, %{"JG_LIMIT" => "5"}) == config_only
      File.rm!(Path.join(ctx.root, "config/.secret.exs"))

      # A directory under config/ is no file of it.
      File.mkdir_p!(Path.join(ctx.root, "config/dev"))
      assert key.(:gate, %{"JG_LIMIT" => "5"}) == config_only

      # Review R2-1: every global input of the cache key that code may read while it
      # compiles: mix.lock, priv/, and the files under the test paths but the tests,
      # which only the workers load.
      last =
        Enum.reduce(
          [
            {"test/fixtures/limit.txt", "5\n"},
            {"test/support/case.ex", "defmodule Case do\nend\n"},
            {"test/test_helper.exs", "ExUnit.start(exclude: [:slow])\n"},
            {"priv/limit.txt", "5\n"},
            {"mix.lock", ~s(%{"jason": {:hex, :jason, "1.4.4"}}\n)}
          ],
          config_only,
          fn {file, text}, before ->
            write!(ctx.root, file, text)
            now = key.(:gate, %{"JG_LIMIT" => "5"})
            refute now == before, "#{file} is not in the build key"
            now
          end
        )

      write!(ctx.root, "test/shop_test.exs", "# a test changed\n")
      assert key.(:gate, %{"JG_LIMIT" => "5"}) == last

      # Nothing else: Mix tracks the sources, and a file outside config/, priv/ and the
      # test paths that is no data file is read by nothing the key covers.
      write!(ctx.root, "lib/shop.ex", "defmodule Shop do\nend\n")
      write!(ctx.root, "notes.txt", "one\n")
      write!(ctx.root, "other/limit.txt", "5\n")
      assert key.(:gate, %{"JG_LIMIT" => "5"}) == last
    end

    test "the cache_env values are in the cache key only when the run uses the cache, from the system by default",
         ctx do
      config = %{ctx.config | cache_env: ["PATH"]}
      git = tracked_git("")

      assert {:ok, %{env_hashes: [{"PATH", sha}]}} =
               Reuse.start(request(ctx, :gate, git, config: config), ["test"])

      assert sha == Footprint.sha(System.get_env("PATH"))

      assert {:ok, %{env_hashes: [{"PATH", "unset"}]}} =
               Reuse.start(request(ctx, :gate, git, config: config, env: %{}), ["test"])

      release = request(ctx, :release, git, config: config, env: %{"PATH" => "x"})
      assert {:ok, %{env_hashes: []}} = Reuse.start(release, ["test"])
    end

    test "a list of globs takes the files matching them, tracked or not", ctx do
      write!(ctx.root, "data/limit.txt", "5\n")
      write!(ctx.root, "data/.seed.txt", "1\n")
      write!(ctx.root, "data/notes.md", "notes\n")
      config = %{ctx.config | cache_inputs: ["data/*.txt", "none/**"]}
      request = request(ctx, :gate, tracked_git(""), config: config)
      assert Reuse.data_files(request, ["test"]) == ["data/.seed.txt", "data/limit.txt"]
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

      assert reuse.miss == %{
               globals: "nothing has been cached yet",
               mutants: %{new: 2},
               unkeyed: []
             }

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
      assert {:ok, %{written: true, entries: 2}} = Reuse.record(reuse, ran, jobs, record_ctx)

      {:ok, same} = Reuse.start(request(ctx, :gate, git), ["test"])
      assert {[_, _], [], same} = Reuse.lookup(same, jobs(), lookup)
      assert same.miss == %{globals: nil, mutants: %{}, unkeyed: []}

      write!(ctx.root, "data/limit.txt", "10\n")
      {:ok, changed} = Reuse.start(request(ctx, :gate, git), ["test"])
      assert {[], [_, _], changed} = Reuse.lookup(changed, jobs(), lookup)

      assert changed.miss == %{
               globals: "data files changed: data/limit.txt",
               mutants: %{new: 2},
               unkeyed: []
             }

      # The configuration and the index's globals are named too.
      other = %{lookup | fingerprint: "other", current: %{lookup.current | globals: "ig2"}}
      assert {[], _jobs, changed} = Reuse.lookup(changed, jobs(), other)

      assert changed.miss.globals ==
               "the configuration changed (.juggernaut.exs, Juggernaut, Elixir, OTP or " <>
                 "mix.lock); mix.lock, config/ or the test support changed; " <>
                 "data files changed: data/limit.txt"
    end

    # HOL-189: the same commit under another value of a variable the tests read reused
    # 100% where the truth was 83.3%. A variable named in `cache_env` joins the globals.
    test "a changed cache_env variable brings down every recorded result, named without its value",
         ctx do
      git = tracked_git("")
      store = Store.root(ctx.root)
      {:ok, _layout} = Layout.ensure(store)
      lookup = %{reuse_ctx(ctx, store) | git: git}
      ctx = %{ctx | config: %{ctx.config | cache_env: ["FEATURE_LIMIT", "UNSET_ONE"]}}
      env = fn value -> [env: %{"FEATURE_LIMIT" => value, "OTHER" => "x"}] end

      {:ok, reuse} = Reuse.start(request(ctx, :gate, git, env.("secret-5")), ["test"])
      {[], jobs, reuse} = Reuse.lookup(reuse, jobs(), lookup)
      results = results()
      ran = run(%{results.killed.mutant_id => results.killed})
      footprints = %{results.killed.mutant_id => killed_footprint()}
      record_ctx = Map.merge(lookup, %{config: ctx.config, footprints: footprints})
      assert {:ok, %{written: true}} = Reuse.record(reuse, ran, jobs, record_ctx)

      # Another variable, not named, changes nothing.
      other = [env: %{"FEATURE_LIMIT" => "secret-5", "OTHER" => "y"}]
      {:ok, same} = Reuse.start(request(ctx, :gate, git, other), ["test"])
      assert {[_], [_], same} = Reuse.lookup(same, jobs(), lookup)
      assert same.miss.globals == nil

      {:ok, changed} = Reuse.start(request(ctx, :gate, git, env.("secret-10")), ["test"])
      assert {[], [_, _], changed} = Reuse.lookup(changed, jobs(), lookup)
      assert changed.miss.globals == "environment variables changed: FEATURE_LIMIT"

      # A variable that goes from set to unset is a change too.
      {:ok, unset} = Reuse.start(request(ctx, :gate, git, env: %{}), ["test"])
      assert {[], [_, _], unset} = Reuse.lookup(unset, jobs(), lookup)
      assert unset.miss.globals == "environment variables changed: FEATURE_LIMIT"

      # The values are never written down, only a hash of each.
      inputs = File.read!(Inputs.file(Layout.cache_file(store)))
      refute inputs =~ "secret"
      assert inputs =~ "FEATURE_LIMIT"
    end

    # Review C-3: an implementation in a new file is linked at consolidation, so it is in
    # no footprint; the protocols the sandbox was built with key every result.
    test "a changed protocol implementation brings down every recorded result, named", ctx do
      git = tracked_git("")
      store = Store.root(ctx.root)
      {:ok, _layout} = Layout.ensure(store)
      lookup = %{reuse_ctx(ctx, store) | git: git}
      ebin = Path.join(Juggernaut.Sandbox.dir(ctx.root), "_build/test/lib/app/ebin")
      File.mkdir_p!(ebin)
      n = System.unique_integer([:positive])

      impl = fn source ->
        for {module, beam} <- Code.compile_string(source),
            do: File.write!(Path.join(ebin, "#{module}.beam"), beam)
      end

      impl.("""
      defprotocol JgReuse#{n} do
        def f(x)
      end

      defimpl JgReuse#{n}, for: Integer do
        def f(x), do: x
      end
      """)

      {:ok, reuse} = Reuse.start(request(ctx, :gate, git), ["test"])
      {[], jobs, reuse} = Reuse.lookup(reuse, jobs(), lookup)
      results = results()
      ran = run(%{results.killed.mutant_id => results.killed})
      footprints = %{results.killed.mutant_id => killed_footprint()}
      record_ctx = Map.merge(lookup, %{config: ctx.config, footprints: footprints})
      assert {:ok, %{written: true}} = Reuse.record(reuse, ran, jobs, record_ctx)

      {:ok, same} = Reuse.start(request(ctx, :gate, git), ["test"])
      assert {[_], [_], same} = Reuse.lookup(same, jobs(), lookup)
      assert same.miss.globals == nil

      impl.("defimpl JgReuse#{n}, for: Atom do\n  def f(x), do: x\nend\n")
      {:ok, changed} = Reuse.start(request(ctx, :gate, git), ["test"])
      assert {[], [_, _], changed} = Reuse.lookup(changed, jobs(), lookup)
      assert changed.miss.globals == "protocol implementations changed: JgReuse#{n}"
    end

    test "a cache written before 0.5.0 says so, not that nothing was cached (HOL-161)", ctx do
      git = tracked_git("")
      store = Store.root(ctx.root)
      {:ok, _layout} = Layout.ensure(store)
      lookup = %{reuse_ctx(ctx, store) | git: git}

      {:ok, reuse} = Reuse.start(request(ctx, :gate, git), ["test"])
      {[], jobs, reuse} = Reuse.lookup(reuse, jobs(), lookup)
      results = results()
      ran = run(%{results.killed.mutant_id => results.killed})
      footprints = %{results.killed.mutant_id => killed_footprint()}
      record_ctx = Map.merge(lookup, %{config: ctx.config, footprints: footprints})
      assert {:ok, %{written: true}} = Reuse.record(reuse, ran, jobs, record_ctx)

      # 0.4 wrote the shards but no inputs.json, and 0.5 changes the configuration.
      path = Layout.cache_file(store)
      File.rm!(Inputs.file(path))
      upgraded = %{lookup | fingerprint: "0.5"}
      {:ok, after_upgrade} = Reuse.start(request(ctx, :gate, git), ["test"])
      assert {[], _jobs, after_upgrade} = Reuse.lookup(after_upgrade, jobs(), upgraded)

      assert after_upgrade.miss.globals ==
               "the cache was written before 0.5.0 (or its inputs.json was removed), so " <>
                 "what changed cannot be named; once after an upgrade from 0.4 this is expected"

      # With no shard left, nothing was cached at all.
      File.rm_rf!(path)
      {:ok, empty} = Reuse.start(request(ctx, :gate, git), ["test"])
      assert {[], _jobs, empty} = Reuse.lookup(empty, jobs(), upgraded)
      assert empty.miss.globals == "nothing has been cached yet"
    end
  end

  describe "path dependencies and files outside the project (HOL-174)" do
    # A sibling of the project, as `{:shared, path: "../<name>"}` names it, and its
    # pathspec from the project.
    defp shared!(ctx) do
      shared = ctx.root <> "-shared"
      on_exit(fn -> File.rm_rf!(shared) end)
      write!(shared, "mix.exs", "defmodule Shared.MixProject do end\n")
      write!(shared, "lib/shared.ex", "defmodule Shared do def limit, do: 10 end\n")
      {shared, "../" <> Path.basename(shared)}
    end

    # Where git puts a directory: `{:ok, "<top>\n<prefix>\n"}` as `git -C <dir> rev-parse
    # --show-toplevel --show-prefix` prints it.
    defp at(top, prefix), do: {:ok, "#{top}\n#{prefix}\n"}

    # A git runner for a project whose repository puts each directory (`where`, expanded
    # directory => `at/2`) somewhere, `cdup` below the top as `git rev-parse --show-cdup`
    # says, listing for each dependency (by its pathspec) `files`, and answering `git
    # status` of the pathspecs with `status`.
    defp repo_git(opts) do
      where = Keyword.get(opts, :where, %{})
      files = Keyword.get(opts, :files, %{})
      status = Keyword.get(opts, :status, fn _specs -> {:ok, ""} end)
      cdup = Keyword.get(opts, :cdup, {:ok, "\n"})

      fn
        ["-C", dir, "rev-parse", "--show-toplevel", "--show-prefix"], _root ->
          Map.get(where, dir, {:error, "fatal: not a git repository"})

        ["rev-parse", "--show-cdup"], _root ->
          cdup

        ["ls-files", "-z", "--" | [first | _] = specs], _root ->
          send(self(), {:ls_files, specs})
          {:ok, Map.get(files, first, "")}

        ["status", "--porcelain", "--" | specs], _root ->
          status.(specs)

        ["ls-files", "-z"], _root ->
          {:ok, "lib/shop.ex\0"}

        ["ls-files", "--", "mix.exs"], _root ->
          {:ok, "mix.exs\n"}

        ["status" | _], _root ->
          {:ok, ""}

        ["rev-parse", "HEAD"], _root ->
          {:ok, "c0ffee\n"}
      end
    end

    # The project one level below the top of its repository, `/r/<name>`, with `shared`
    # beside it.
    defp sibling_git(ctx, shared, opts) do
      where = %{ctx.root => at("/r", "app/"), shared => at("/r", "shared/")}
      repo_git([where: where] ++ opts)
    end

    # What a dependency at `spec` leaves out: its documentation, as `:tracked` does, and its
    # tests.
    defp dep_excluded(spec),
      do: [
        ":(exclude,glob)#{spec}/*.md",
        ":(exclude)#{spec}/docs",
        ":(exclude)#{spec}/.github",
        ":(exclude)#{spec}/test"
      ]

    test "every file of a path dependency inside the repository but its docs and tests is a data file (R2-1)",
         ctx do
      {shared, _spec} = shared!(ctx)
      listing = "../shared/lib/shared.ex\0../shared/mix.exs\0"
      request = request(ctx, :gate, sibling_git(ctx, shared, files: %{"../shared" => listing}))
      request = Map.put(request, :path_deps, [shared])
      files = ["../shared/lib/shared.ex", "../shared/mix.exs"]
      assert Reuse.data_files(request, ["test"]) == files

      # All of it is listed, `src/`, `include/` and data files too, less its docs and tests.
      assert_received {:ls_files, specs}
      assert specs == ["../shared" | dep_excluded("../shared")]

      # Whatever cache_inputs names, a path dependency is code the results rest on.
      config = %{ctx.config | cache_inputs: ["none/*"]}
      assert Reuse.data_files(%{request | config: config}, ["test"]) == files
    end

    test "a path dependency is named as git spells it, not as mix.exs does (F5)", ctx do
      # `path: "../Shared"` on a case-insensitive file system: git's spelling is `shared`.
      spelled = Path.join(Path.dirname(ctx.root), "Shared")
      where = %{ctx.root => at("/r", "app/"), spelled => at("/r", "shared/")}
      git = repo_git(where: where, files: %{"../shared" => "../shared/mix.exs\0"})
      request = request(ctx, :gate, git, path_deps: [spelled])
      assert Reuse.data_files(request, ["test"]) == ["../shared/mix.exs"]
    end

    test "a path dependency inside the project is named from it", ctx do
      vendored = Path.join(ctx.root, "vendor/dep")
      where = %{ctx.root => at("/r", ""), vendored => at("/r", "vendor/dep/")}
      git = repo_git(where: where, files: %{"vendor/dep" => "vendor/dep/lib/dep.ex\0"})
      request = request(ctx, :gate, git, path_deps: [vendored])
      assert Reuse.data_files(request, ["test"]) == ["vendor/dep/lib/dep.ex"]

      # :tracked lists it too; it counts once.
      listed = fn
        ["ls-files", "-z"], _root -> {:ok, "lib/shop.ex\0vendor/dep/lib/dep.ex\0"}
        args, root -> git.(args, root)
      end

      request = request(ctx, :gate, listed, path_deps: [vendored])
      assert Reuse.data_files(request, ["test"]) == ["vendor/dep/lib/dep.ex"]
    end

    test "an uncommitted change in a path dependency keeps a gate run from writing", ctx do
      {shared, _spec} = shared!(ctx)

      status = fn specs ->
        if "../shared" in specs, do: {:ok, " M shared/lib/shared.ex\n"}, else: {:ok, ""}
      end

      git = sibling_git(ctx, shared, status: status)
      request = request(ctx, :gate, git, path_deps: [shared])
      assert {:ok, %{writable?: false, unwritable: reason}} = Reuse.start(request, ["test"])
      assert reason =~ "uncommitted changes in shared/lib/shared.ex"
      assert {:dirty, _reason} = Reuse.clean(request, ["test"])
    end

    test "a path dependency outside the repository is named, and in no key (F4)", ctx do
      {shared, spec} = shared!(ctx)

      dirty = fn specs ->
        if Enum.any?(specs, &(&1 =~ "shared")), do: {:ok, " M x\n"}, else: {:ok, ""}
      end

      # In another repository, in none, or the project itself without git.
      for where <- [
            %{ctx.root => at("/r", "app/"), shared => at("/other", "")},
            %{ctx.root => at("/r", "app/")},
            %{}
          ] do
        git = repo_git(where: where, status: dirty)
        request = request(ctx, :gate, git, path_deps: [shared])
        assert Reuse.data_files(request, ["test"]) == []
        assert {:ok, reuse} = Reuse.start(request, ["test"])
        assert reuse.writable?
        assert reuse.unkeyed == [spec]

        assert reuse.warnings == [
                 %{
                   code: :path_dep_outside_repository,
                   message:
                     "the path dependency #{spec} is outside the git repository, so no " <>
                       "cache key covers it: after changing it, run with --lane release, and " <>
                       "delete _build/juggernaut/cache to drop the old results (--no-cache " <>
                       "neither reads nor refreshes them)",
                   file: nil,
                   line: nil
                 }
               ]
      end

      # Several are named in the order mix.exs gives them, each beside the ones inside.
      [b, c, a] = for name <- ["b", "c", "a"], do: Path.join(Path.dirname(ctx.root), name)
      git = repo_git(where: %{ctx.root => at("/r", "app/"), shared => at("/r", "shared/")})
      request = request(ctx, :gate, git, path_deps: [b, shared, c, a])
      assert {:ok, %{unkeyed: ["../b", "../c", "../a"]}} = Reuse.start(request, ["test"])

      # A run that does not use the cache has nothing to warn about.
      git = repo_git(where: %{ctx.root => at("/r", "app/")})
      request = request(ctx, :release, git, path_deps: [shared])
      assert {:ok, %{unkeyed: [], warnings: []}} = Reuse.start(request, ["test"])
    end

    test "the path dependencies outside the repository are told with the cache's misses",
         ctx do
      {shared, spec} = shared!(ctx)
      store = Store.root(ctx.root)
      {:ok, _layout} = Layout.ensure(store)
      git = repo_git(where: %{ctx.root => at("/r", "app/")})
      lookup = %{reuse_ctx(ctx, store) | git: git}

      {:ok, reuse} = Reuse.start(request(ctx, :gate, git, path_deps: [shared]), ["test"])
      {[], _jobs, reuse} = Reuse.lookup(reuse, jobs(), lookup)

      assert reuse.miss == %{
               globals: "nothing has been cached yet",
               mutants: %{new: 2},
               unkeyed: [spec]
             }
    end

    test "a glob inside the repository but outside the project is hashed", ctx do
      {shared, spec} = shared!(ctx)
      git = repo_git(cdup: {:ok, "../\n"})

      for glob <- [
            "#{spec}/lib/*.ex",
            Path.join(shared, "lib/*.ex"),
            "#{spec}/{lib,none}/*.ex"
          ] do
        config = %{ctx.config | cache_inputs: [glob]}
        request = request(ctx, :gate, git, config: config)
        assert Reuse.data_files(request, ["test"]) == ["#{spec}/lib/shared.ex"]
        assert {:ok, reuse} = Reuse.start(request, ["test"])
        assert [{_file, sha}] = reuse.data_hashes
        assert sha != "missing"
      end
    end

    test "a glob that leaves the git repository stops a run that uses the cache (F3)", ctx do
      {shared, spec} = shared!(ctx)
      write!(ctx.root, "data/limit.txt", "5\n")

      for glob <- [
            "#{spec}/lib/*.ex",
            Path.join(shared, "lib/*.ex"),
            "data/../../x/*",
            # `..` after a wildcard: where it leads cannot be told before matching (F8).
            "{../../x,lib}/*.txt",
            "lib/*/../../../x/*",
            # Each wildcard starts the pattern, and a `..` beside a brace or a comma counts,
            # even where the path would come back inside.
            "lib/*/../data/*.txt",
            "lib/?/../data/limit.txt",
            "lib/[ab]/../data/limit.txt",
            "{..,lib}/*.txt",
            "{lib,..}/*.txt",
            # The file system's root: its `/` is the whole literal prefix.
            "/*"
          ],
          lane <- [:gate, :inner] do
        config = %{ctx.config | cache_inputs: ["data/*.txt", glob]}
        request = request(ctx, lane, repo_git([]), config: config)

        assert {:error, %Error{type: :config, category: "config", message: message}} =
                 Reuse.start(request, ["test"])

        assert message ==
                 ".juggernaut.exs: cache_inputs names files outside the git repository, or " <>
                   "uses .. after a wildcard (#{inspect(glob)}); git cannot tell whether " <>
                   "they are committed, so name files inside it"
      end

      # Every such glob is named, and kept in the details.
      globs = ["../a/*", "../b/*"]
      config = %{ctx.config | cache_inputs: ["data/*.txt" | globs]}
      request = request(ctx, :gate, repo_git([]), config: config)
      assert {:error, error} = Reuse.start(request, ["test"])
      assert error.message =~ ~s{("../a/*", "../b/*");}
      assert error.details == %{file: ".juggernaut.exs", cache_inputs: globs}

      # A glob that leaves a directory and comes back before any wildcard stays inside, as
      # does a plain file name or a glob that starts with a wildcard.
      for glob <- ["lib/../data/*.txt", "data/limit.txt", "{data,none}/*.txt"] do
        config = %{ctx.config | cache_inputs: [glob]}
        request = request(ctx, :gate, repo_git([]), config: config)

        assert {:ok, %{data_hashes: [{"data/limit.txt", _sha}]}} =
                 Reuse.start(request, ["test"])
      end
    end

    test "a glob that leaves the git repository only warns where the cache is not used (F3)",
         ctx do
      config = %{ctx.config | cache_inputs: ["../a/*", "data/*.txt"]}

      for request <- [
            request(ctx, :release, repo_git([]), config: config),
            request(ctx, :gate, repo_git([]), config: config, cache: false),
            request(ctx, :gate, repo_git([]), config: %{config | cache: false}),
            # Without git, the same rule against the project.
            request(ctx, :release, repo_git(cdup: {:error, "fatal: not a git repository"}),
              config: config
            )
          ] do
        assert {:ok, %{mode: :off, warnings: [warning]}} = Reuse.start(request, ["test"])

        assert warning == %{
                 code: :cache_inputs_outside_repository,
                 message:
                   "cache_inputs names files outside the git repository, or uses .. after a " <>
                     "wildcard (\"../a/*\"); this run does not use the cache, so it goes on",
                 file: ".juggernaut.exs",
                 line: nil
               }
      end
    end

    test "without git, a glob that leaves the project only warns: such a run writes no cache (R2-3)",
         ctx do
      write!(ctx.root, "data/limit.txt", "5\n")
      config = %{ctx.config | cache_inputs: ["../a/*", "data/*.txt"]}
      no_git = fn _args, _root -> {:error, "fatal: not a git repository"} end

      for lane <- [:gate, :inner] do
        assert {:ok, reuse} = Reuse.start(request(ctx, lane, no_git, config: config), ["test"])
        refute reuse.writable?
        assert reuse.mode != :off
        assert [{"data/limit.txt", _sha}] = reuse.data_hashes

        assert reuse.warnings == [
                 %{
                   code: :cache_inputs_outside_repository,
                   message:
                     "cache_inputs names files outside the git repository, or uses .. after " <>
                       "a wildcard (\"../a/*\"); without git this run writes no cache, so it " <>
                       "goes on",
                   file: ".juggernaut.exs",
                   line: nil
                 }
               ]
      end

      # Its path dependencies are in no key either: the glob is told first.
      {shared, spec} = shared!(ctx)
      request = request(ctx, :gate, no_git, config: config, path_deps: [shared])
      assert {:ok, %{unkeyed: [^spec], warnings: warnings}} = Reuse.start(request, ["test"])

      assert Enum.map(warnings, & &1.code) == [
               :cache_inputs_outside_repository,
               :path_dep_outside_repository
             ]
    end

    test "against a real repository: the project below its top, a symlinked dependency",
         ctx do
      # /top/app (the project), /top/real/shared (the dependency) and /top/shared_link, a
      # link to it, as `{:shared, path: "../shared_link"}` reaches it (F2, F10).
      top = ctx.root <> "-repo"
      on_exit(fn -> File.rm_rf!(top) end)
      app = Path.join(top, "app")
      write!(app, "mix.exs", "defmodule App.MixProject do end\n")
      write!(app, "lib/app.ex", "defmodule App do end\n")
      real = Path.join(top, "real/shared")
      write!(real, "mix.exs", "defmodule Shared.MixProject do end\n")
      write!(real, "lib/shared.ex", "defmodule Shared do def limit, do: 10 end\n")
      write!(real, "INTRO.md", "# Shared\n")
      write!(real, "test/shared_test.exs", "# a test\n")
      # Mix compiles `src/*.erl` too (N1), and a function can read a data file anywhere in
      # the dependency (N2); its docs are left out as the project's are.
      write!(real, "src/shared_erl.erl", "-module(shared_erl).\n")
      write!(real, "limits/limit.txt", "10\n")
      write!(real, "docs/guide.md", "# Guide\n")
      write!(real, ".github/ci.yml", "on: push\n")
      :ok = File.ln_s("real/shared", Path.join(top, "shared_link"))
      outside = ctx.root <> "-outside"
      on_exit(fn -> File.rm_rf!(outside) end)
      write!(outside, "mix.exs", "defmodule Outside.MixProject do end\n")
      git!(top, ["init", "-q", "-b", "main"])
      git!(top, ["add", "."])
      git!(top, ["commit", "-q", "-m", "init"])

      {:ok, config} = Config.load(app, %{})
      deps = [Path.join(top, "shared_link"), outside]

      request = %{
        root: app,
        config: config,
        lane: :gate,
        git: &Checkout.quiet/2,
        cache: true,
        path_deps: deps
      }

      files = [
        "../real/shared/lib/shared.ex",
        "../real/shared/limits/limit.txt",
        "../real/shared/mix.exs",
        "../real/shared/src/shared_erl.erl",
        "mix.exs"
      ]

      assert Reuse.data_files(request, ["test"]) == files
      assert {:ok, reuse} = Reuse.start(request, ["test"])
      assert reuse.writable?
      assert Enum.map(reuse.data_hashes, &elem(&1, 0)) == files
      assert reuse.unkeyed == [Path.relative_to(outside, app, force: true)]

      File.write!(Path.join(real, "lib/shared.ex"), "defmodule Shared do def limit, do: 15 end\n")
      assert {:ok, changed} = Reuse.start(request, ["test"])
      refute changed.writable?
      assert changed.unwritable =~ "uncommitted changes in real/shared/lib/shared.ex"
      assert changed.data != reuse.data

      git!(top, ["commit", "-qam", "limit 15"])

      # So is one to its Erlang source (N1) or to a data file it reads (N2).
      for {file, body} <- [
            {"src/shared_erl.erl", "-module(shared_erl). % 15\n"},
            {"limits/limit.txt", "15\n"}
          ] do
        {:ok, before} = Reuse.start(request, ["test"])
        File.write!(Path.join(real, file), body)
        assert {:ok, %{writable?: false} = dirty} = Reuse.start(request, ["test"])
        assert dirty.unwritable =~ "uncommitted changes in real/shared/#{file}"
        assert dirty.data != before.data
        git!(top, ["commit", "-qam", file])
      end

      # A change to its docs or tests is not a change to the dependency.
      {:ok, committed} = Reuse.start(request, ["test"])

      for {file, body} <- [
            {"INTRO.md", "# Shared, again\n"},
            {"docs/guide.md", "# Guide, again\n"},
            {".github/ci.yml", "on: pull_request\n"},
            {"test/shared_test.exs", "# another test\n"}
          ],
          do: File.write!(Path.join(real, file), body)

      assert {:ok, %{writable?: true, data: data}} = Reuse.start(request, ["test"])
      assert data == committed.data
    end
  end

  defp git!(dir, args) do
    {_out, 0} =
      System.cmd("git", ["-c", "user.email=t@t", "-c", "user.name=t" | args],
        cd: dir,
        stderr_to_stdout: true
      )

    :ok
  end
end
