defmodule Juggernaut.CacheTest do
  use Juggernaut.UnitCase, async: true

  import Juggernaut.CacheHelpers

  alias Juggernaut.Cache
  alias Juggernaut.Cache.CompileInputs
  alias Juggernaut.Cache.Footprint
  alias Juggernaut.Cache.Shard
  alias Juggernaut.Result

  setup do
    root = project!()
    on_exit(fn -> File.rm_rf!(root) end)
    %{root: root, mutants: mutants(), results: results()}
  end

  describe "mode/3" do
    test "the gate lane reads and writes, the inner lane only reads" do
      assert Cache.mode(:gate, true, true) == :read_write
      assert Cache.mode(:inner, true, true) == :read
    end

    test "the release lane, --no-cache and cache: false use no cache" do
      assert Cache.mode(:release, true, true) == :off
      assert Cache.mode(:gate, true, false) == :off
      assert Cache.mode(:inner, false, true) == :off
    end
  end

  describe "entry/4" do
    test "a controlled kill records its footprint within the paths and its killer's file",
         %{root: root, mutants: m, results: r} do
      assert {:ok, entry} = Cache.entry(m.killed, r.killed, killed_footprint(), record_ctx(root))

      assert entry["status"] == "killed"
      assert entry["commit"] == "c0ffee"
      assert entry["run_id"] == "20261124T100000Z-aaaa"
      assert Map.keys(entry["tests"]) == ["test/shop_test.exs"]

      assert entry["footprint"]["lib/shop.ex"]["functions"] |> Map.keys() |> Enum.sort() ==
               ["#around", "Elixir.Shop|price/1", "Elixir.Shop|total/1"]

      refute Map.has_key?(entry["footprint"], "deps/x/x.ex")
    end

    test "a survivor records every function its job ran and every test file that ran",
         %{root: root, mutants: m, results: r} do
      assert {:ok, entry} =
               Cache.entry(m.survived, r.survived, survived_footprint(), record_ctx(root))

      assert Map.keys(entry["tests"]) == ["test/other_test.exs"]

      assert entry["footprint"]["lib/shop.ex"]["functions"] |> Map.keys() |> Enum.sort() ==
               ["#around", "Elixir.Shop|price/1", "Elixir.Shop|unused/1"]
    end

    test "a survivor whose job was not traced is not recorded",
         %{root: root, mutants: m, results: r} do
      assert Cache.entry(m.survived, r.survived, nil, record_ctx(root)) == :skip
    end

    test "results that are not recorded", %{root: root, mutants: m, results: r} do
      ctx = record_ctx(root)
      foot = killed_footprint()

      # A kill without a footprint, an uncontrolled or failed control in a controlled lane.
      assert Cache.entry(m.killed, r.killed, nil, ctx) == :skip
      assert Cache.entry(m.killed, struct!(r.killed, control: :skipped), foot, ctx) == :skip
      assert Cache.entry(m.killed, struct!(r.killed, control: nil), foot, ctx) == :skip

      # A reused result, a boot-lane kill, and statuses that are never cached.
      assert Cache.entry(m.killed, struct!(r.killed, reused_from: "earlier"), foot, ctx) == :skip
      assert Cache.entry(m.killed, struct!(r.killed, selection: :boot), foot, ctx) == :skip

      # A boot-set mutant settled on a warm worker (a warm-safe declaration): decided afresh.
      assert Cache.entry(m.killed, struct!(r.killed, selection: :warm_first), foot, ctx) == :skip

      for status <- [
            :no_coverage,
            :pending,
            :harness_error,
            :compile_error,
            :unproven,
            :ignored,
            :equivalent
          ],
          do: assert(Cache.entry(m.killed, struct!(r.killed, status: status), foot, ctx) == :skip)
    end

    # Design notes §10.7: only the run that died goes uncached; a retry that settles the
    # mutant on a fresh worker is a whole run, recorded with the death it followed.
    test "a result a retry settled after a death by signal is recorded",
         %{root: root, mutants: m, results: r} do
      settled = struct!(r.killed, signals: ["SIGKILL"])

      assert {:ok, entry} = Cache.entry(m.killed, settled, killed_footprint(), record_ctx(root))
      assert entry["result"]["signals"] == ["SIGKILL"]
    end

    # HOL-610: a verified mark is the run's that measured it; a later run reusing the
    # entry measured nothing, so the entry is recorded unverified.
    test "a verified kill is recorded without its verified mark",
         %{root: root, mutants: m, results: r} do
      verified = struct!(r.killed, verified: true)

      assert {:ok, entry} = Cache.entry(m.killed, verified, killed_footprint(), record_ctx(root))
      assert entry["status"] == "killed"
      refute Map.has_key?(entry["result"], "verified")
    end

    test "an uncontrolled lane records its kills", %{root: root, mutants: m, results: r} do
      ctx = %{record_ctx(root) | controlled?: false}

      assert {:ok, _entry} =
               Cache.entry(
                 m.killed,
                 struct!(r.killed, control: :skipped),
                 killed_footprint(),
                 ctx
               )
    end

    test "a kill with no single killer rests on every file of its tests",
         %{root: root, mutants: m, results: r} do
      deadline =
        struct!(r.killed,
          killed_by: nil,
          kill_kind: :timeout,
          tests: r.killed.tests ++ r.survived.tests
        )

      assert {:ok, entry} = Cache.entry(m.killed, deadline, killed_footprint(), record_ctx(root))

      assert entry["tests"] |> Map.keys() |> Enum.sort() == [
               "test/other_test.exs",
               "test/shop_test.exs"
             ]
    end

    test "entries/2 gives every entry entry/4 gives, and skips the same",
         %{root: root, mutants: m, results: r} do
      ctx = record_ctx(root)
      {:ok, killed} = Cache.entry(m.killed, r.killed, killed_footprint(), ctx)
      {:ok, survived} = Cache.entry(m.survived, r.survived, survived_footprint(), ctx)

      items = [
        {m.killed, r.killed, killed_footprint()},
        {m.survived, r.survived, survived_footprint()}
      ]

      assert Cache.entries(items, ctx) == %{m.killed.key => killed, m.survived.key => survived}
      assert Cache.entries([{m.survived, r.survived, nil}], ctx) == %{}
      assert killed["file"] == m.killed.file
    end

    test "a footprint file that cannot be read records nothing", %{
      root: root,
      mutants: m,
      results: r
    } do
      footprint = [{"lib/gone.ex", Gone, :f, 0} | killed_footprint()]
      assert Cache.entry(m.killed, r.killed, footprint, record_ctx(root)) == :skip
    end

    test "a kill or survivor without a covering selection, and a kill with no test files",
         %{root: root, mutants: m, results: r} do
      ctx = record_ctx(root)
      foot = killed_footprint()

      assert Cache.entry(m.killed, struct!(r.killed, selection: :none), foot, ctx) == :skip
      assert Cache.entry(m.survived, struct!(r.survived, selection: :none), nil, ctx) == :skip

      lone = struct!(r.killed, killed_by: nil, kill_kind: :timeout, tests: [])
      assert Cache.entry(m.killed, lone, foot, ctx) == :skip
    end

    test "a kill whose control recovered on a fresh worker is recorded",
         %{root: root, mutants: m, results: r} do
      recovered = struct!(r.killed, control: :recovered)

      assert {:ok, _entry} =
               Cache.entry(m.killed, recovered, killed_footprint(), record_ctx(root))
    end

    test "a named killer's file is the only one a kill rests on",
         %{root: root, mutants: m, results: r} do
      killed = struct!(r.killed, tests: r.killed.tests ++ r.survived.tests)
      assert {:ok, entry} = Cache.entry(m.killed, killed, killed_footprint(), record_ctx(root))
      assert Map.keys(entry["tests"]) == ["test/shop_test.exs"]
    end

    test "the footprint keeps functions under any path, given with or without a slash",
         %{root: root, mutants: m, results: r} do
      write!(root, "src/extra.ex", "defmodule Extra do\n  def f, do: 1\nend\n")
      write!(root, "libx/near.ex", "defmodule Near do\n  def f, do: 1\nend\n")
      ctx = %{record_ctx(root) | paths: ["src/", "lib"]}

      footprint = [
        {"src/extra.ex", Extra, :f, 0},
        {"libx/near.ex", Near, :f, 0} | killed_footprint()
      ]

      assert {:ok, entry} = Cache.entry(m.killed, r.killed, footprint, ctx)
      assert entry["footprint"] |> Map.keys() |> Enum.sort() == ["lib/shop.ex", "src/extra.ex"]
    end
  end

  describe "two test files" do
    test "a kill resting on two test files is recorded only when both are hashed, and stands only while both are unchanged",
         %{root: root, mutants: m, results: r} do
      deadline =
        struct!(r.killed,
          killed_by: nil,
          kill_kind: :timeout,
          tests: r.killed.tests ++ r.survived.tests
        )

      ctx = record_ctx(root)
      partial = %{ctx | tests: Map.delete(ctx.tests, "test/other_test.exs")}
      assert Cache.entry(m.killed, deadline, killed_footprint(), partial) == :skip

      {:ok, entry} = Cache.entry(m.killed, deadline, killed_footprint(), ctx)
      cache = Cache.put(%Cache{globals: "g"}, %{m.killed.key => entry})
      [killed_job, _survived_job] = jobs()
      assert Cache.lookup(cache, [killed_job], lookup_ctx(root)).stats.hits == 1

      write!(root, "test/other_test.exs", "defmodule OtherTest do\nend\n")
      assert Cache.lookup(cache, [killed_job], lookup_ctx(root)).stats.reasons == %{tests: 1}
    end
  end

  describe "lookup/3" do
    test "an unchanged project reuses both results, with the recorded run and time", %{root: root} do
      cache = recorded(root)
      outcome = Cache.lookup(cache, jobs(), lookup_ctx(root))

      assert outcome.misses == []
      assert outcome.stats == %{hits: 2, misses: 0, recorded_ms: 43, reasons: %{}}

      for {job, result} <- outcome.reused do
        assert result.mutant_id == job.mutant.id
        assert result.reused_from == "20261124T100000Z-aaaa"
        assert result.worker == nil
      end

      assert [
               {_job,
                %Result{
                  status: :killed,
                  kill_kind: :assertion,
                  killed_by: %{file: "test/shop_test.exs"}
                }}
               | _
             ] =
               outcome.reused
    end

    test "a warm-first job is never reused: the boot lane decides its mutant", %{root: root} do
      jobs = Enum.map(jobs(), &Map.put(&1, :warm_first, true))
      outcome = Cache.lookup(recorded(root), jobs, lookup_ctx(root))

      assert outcome.reused == []
      assert outcome.stats.reasons == %{boot: 2}
      assert outcome.misses == jobs
    end

    test "a warm-safe job is never reused either: it is decided afresh", %{root: root} do
      jobs = Enum.map(jobs(), &Map.put(&1, :selection, :warm_first))
      outcome = Cache.lookup(recorded(root), jobs, lookup_ctx(root))
      assert outcome.reused == [] and outcome.stats.reasons == %{boot: 2}
    end

    test "a mutant with no entry is a miss of reason :new", %{root: root} do
      outcome = Cache.lookup(%Cache{globals: "g"}, jobs(), lookup_ctx(root))
      assert outcome.stats == %{hits: 0, misses: 2, recorded_ms: 0, reasons: %{new: 2}}
      assert length(outcome.misses) == 2
    end

    test "entries of a weakened commit do not stand", %{root: root} do
      outcome = Cache.lookup(recorded(root), jobs(), lookup_ctx(root, ["c0ffee"]))
      assert outcome.stats.reasons == %{weakened: 2}
    end

    test "a new covering test outside the survivor's files brings it down", %{root: root} do
      [killed, survived] = jobs()
      survived = %{survived | tests: survived.tests ++ [{ShopTest, :"test total"}]}
      outcome = Cache.lookup(recorded(root), [killed, survived], lookup_ctx(root))

      assert outcome.stats.reasons == %{coverage: 1}
      assert [%{mutant: %{id: "Shop.unused/1:return_value:bbbb222"}}] = outcome.misses
    end

    test "reused results and misses keep the order of the jobs, with each miss's reason",
         %{root: root} do
      [killed, survived] = jobs()
      cache = recorded(root)
      fresh = fn id -> %{killed | mutant: %{killed.mutant | id: id, key: "new-" <> id}} end
      jobs = [fresh.("z"), survived, fresh.("a"), killed, fresh.("m")]

      outcome = Cache.lookup(cache, jobs, lookup_ctx(root))
      assert Enum.map(outcome.reused, &elem(&1, 0)) == [survived, killed]
      assert Enum.map(outcome.misses, & &1.mutant.id) == ["z", "a", "m"]

      # The killed entry rests on total/1, the survivor on test/other_test.exs.
      write!(root, "lib/shop.ex", String.replace(source(), "&price/1))", "&price/1)) + 0"))
      write!(root, "test/other_test.exs", "defmodule OtherTest do\nend\n")

      assert Cache.lookup(cache, jobs(), lookup_ctx(root)).stats.reasons ==
               %{code: 1, tests: 1}
    end

    test "a survivor falls when a function its job ran changes, though its own did not",
         %{root: root} do
      cache = recorded(root)
      # price/1 ran in the survivor's job: a caller or collaborator now using the mutated
      # value can kill it with the unchanged test, so the survivor must run again.
      write!(root, "lib/shop.ex", String.replace(source(), "x * @rate", "x * @rate + 0"))
      outcome = Cache.lookup(cache, jobs(), lookup_ctx(root))
      assert outcome.stats.reasons == %{code: 2}
      assert outcome.reused == []
    end

    test "a covering test missing from the inventory brings a survivor down", %{root: root} do
      [killed, survived] = jobs()
      survived = %{survived | tests: survived.tests ++ [{GoneTest, :"test gone"}]}
      outcome = Cache.lookup(recorded(root), [killed, survived], lookup_ctx(root))
      assert outcome.stats.reasons == %{coverage: 1}
    end
  end

  # HOL-183: code another file compiles in (a struct's defaults, a macro, `@attr B.f()`,
  # a `use`, an `@external_resource`) is in no function hash. A change to it kept every
  # cached result: 100.0% PASS where a fresh run gave 71.4% FAIL (F3).
  describe "compile-time inputs (HOL-183)" do
    @limit "defmodule Limit do\n  defstruct max: 10\nend\n"

    defp compile(graph, externals \\ %{}), do: CompileInputs.new(graph, externals)

    test "a change to a file the footprint's code depends on at compile time brings it down",
         %{root: root} do
      write!(root, "lib/limit.ex", @limit)

      cache =
        recorded(root, "g", "c0ffee", compile(%{"lib/shop.ex" => %{"lib/limit.ex" => "compile"}}))

      assert length(reused_keys(cache, root)) == 2

      write!(root, "lib/limit.ex", String.replace(@limit, "10", "5"))
      outcome = Cache.lookup(cache, jobs(), lookup_ctx(root))
      assert outcome.stats.reasons == %{code: 2}
    end

    test "so does a change to what a test file compiles in, for the entries resting on it",
         %{root: root} do
      write!(root, "lib/limit.ex", @limit)
      graph = %{"test/shop_test.exs" => %{"lib/limit.ex" => "export"}}
      cache = recorded(root, "g", "c0ffee", compile(graph))

      # The test builds %Limit{}: its defaults are compiled into the test, not run.
      write!(root, "lib/limit.ex", String.replace(@limit, "10", "5"))
      outcome = Cache.lookup(cache, jobs(), lookup_ctx(root))
      assert outcome.stats.reasons == %{code: 1}
      assert [{%{mutant: %{function: {:unused, 1}}}, _survivor}] = outcome.reused
    end

    test "and a change to a file read while compiling (@external_resource)", %{root: root} do
      write!(root, "INTRO.md", "# Shop\n")
      cache = recorded(root, "g", "c0ffee", compile(%{}, %{"lib/shop.ex" => ["INTRO.md"]}))
      assert length(reused_keys(cache, root)) == 2

      write!(root, "INTRO.md", "# Shop, renamed\n")
      assert Cache.lookup(cache, jobs(), lookup_ctx(root)).stats.reasons == %{code: 2}
    end

    test "a run-time dependency and a file no input names change nothing", %{root: root} do
      write!(root, "lib/limit.ex", @limit)
      write!(root, "lib/other.ex", "defmodule Other do\nend\n")

      cache =
        recorded(root, "g", "c0ffee", compile(%{"lib/shop.ex" => %{"lib/limit.ex" => "runtime"}}))

      write!(root, "lib/limit.ex", String.replace(@limit, "10", "5"))
      write!(root, "lib/other.ex", "defmodule Other do\n  def x, do: 1\nend\n")
      assert length(reused_keys(cache, root)) == 2
    end

    test "an input that cannot be read when recording is left out, not the entry", %{root: root} do
      cache =
        recorded(root, "g", "c0ffee", compile(%{"lib/shop.ex" => %{"lib/gone.ex" => "compile"}}))

      assert length(reused_keys(cache, root)) == 2
    end

    test "a whole-file input survives the shard format", %{root: root} do
      write!(root, "lib/limit.ex", @limit)

      cache =
        recorded(root, "g", "c0ffee", compile(%{"lib/shop.ex" => %{"lib/limit.ex" => "compile"}}))

      path = Path.join(root, "cache")
      assert Cache.write(path, cache) == :ok
      loaded = Cache.load(path, "g")
      assert loaded.entries == cache.entries

      write!(root, "lib/limit.ex", String.replace(@limit, "10", "5"))
      assert Cache.lookup(loaded, jobs(), lookup_ctx(root)).stats.reasons == %{code: 2}
    end

    test "an export-only input stands while its exports do, whatever its function bodies become",
         %{root: root} do
      limit = "defmodule Limit do\n  defstruct max: 10\n  def max, do: 10\nend\n"
      write!(root, "lib/limit.ex", limit)
      graph = %{"test/shop_test.exs" => %{"lib/limit.ex" => "export"}}
      cache = recorded(root, "g", "c0ffee", compile(graph))

      # A function body: Mix recompiles nothing that builds %Limit{} for it.
      write!(root, "lib/limit.ex", String.replace(limit, "do: 10", "do: 11"))
      assert length(reused_keys(cache, root)) == 2

      # A function renamed: the exports changed.
      write!(root, "lib/limit.ex", String.replace(limit, "def max", "def most"))
      assert Cache.lookup(cache, jobs(), lookup_ctx(root)).stats.reasons == %{code: 1}
    end
  end

  # Review C-4: a named document is an input of the entries resting on a file that names
  # it, not of the whole cache.
  describe "named documents" do
    defp with_docs(root, docs, compile \\ CompileInputs.new(%{}, %{})) do
      ctx = %{record_ctx(root) | compile: compile} |> Map.put(:docs, docs)
      %{killed: killed, survived: survived} = mutants()
      {:ok, k} = Cache.entry(killed, results().killed, killed_footprint(), ctx)
      {:ok, s} = Cache.entry(survived, results().survived, survived_footprint(), ctx)
      Cache.put(%Cache{globals: "g"}, %{killed.key => k, survived.key => s})
    end

    test "drop only the entries whose test files name them", %{root: root} do
      write!(root, "STANDARDS.md", "# Rules\n")
      write!(root, "INTRO.md", "# Shop\n")
      shop_test = File.read!(Path.join(root, "test/shop_test.exs"))
      write!(root, "test/shop_test.exs", shop_test <> "File.read!(\"STANDARDS.md\")\n")
      cache = with_docs(root, ["INTRO.md", "STANDARDS.md"])

      # A document no file names costs nothing.
      write!(root, "INTRO.md", "# Shop, renamed\n")
      assert length(reused_keys(cache, root)) == 2

      write!(root, "STANDARDS.md", "# Rules, changed\n")
      outcome = Cache.lookup(cache, jobs(), lookup_ctx(root))
      assert outcome.stats.reasons == %{code: 1}
      assert [{%{mutant: %{function: {:unused, 1}}}, _survivor}] = outcome.reused
    end

    # Review R2-2: code that names a doc may run where no footprint sees it (an
    # application's start/2), so a doc only code names is a data file of every entry
    # (`Juggernaut.Engine.Reuse.data_files/2`), not an input of the entries resting on it.
    test "not those whose code, or its compile-time inputs, name them", %{root: root} do
      write!(root, "docs/rates.md", "2\n")
      write!(root, "NOTES.md", "n\n")
      write!(root, "lib/shop.ex", source() <> "# rates: \"docs/rates.md\"\n")
      write!(root, "lib/limit.ex", "defmodule Limit do\n  @notes \"NOTES.md\"\nend\n")
      graph = %{"test/other_test.exs" => %{"lib/limit.ex" => "export"}}
      cache = with_docs(root, ["NOTES.md", "docs/rates.md"], compile(graph))

      write!(root, "NOTES.md", "m\n")
      write!(root, "docs/rates.md", "3\n")
      assert length(reused_keys(cache, root)) == 2
    end
  end

  # HOL-610, round 7d: a module test load code calls is known outside the file when the
  # sandbox built it or the VM can load it; any other is unknown, so not provable.
  describe "known/1" do
    @tag :tmp
    test "knows a module the sandbox built or the VM loads, and no other", %{tmp_dir: dir} do
      refute Cache.known(dir).(Zq.Built)
      ebin = Path.join(dir, "_build/test/lib/app/ebin")
      File.mkdir_p!(ebin)
      File.write!(Path.join(ebin, "Elixir.Zq.Built.beam"), "a beam")
      File.write!(Path.join(dir, "_build/test/lib/app/Elixir.Zq.Loose.beam"), "not in ebin")
      known = Cache.known(dir)
      assert known.(Zq.Built)
      assert known.(String)
      assert known.(:timer)
      refute known.(Zq.Loose)
      refute known.(Zq.Other)
    end
  end

  # Review C-3: an implementation added in a new file is linked at consolidation, so it is
  # in no footprint or compile graph; the protocols are keyed whole.
  describe "protocols/1" do
    @tag :tmp
    test "hashes the types each protocol is implemented for, not a consolidated beam",
         %{tmp_dir: dir} do
      assert Cache.protocols(dir) == []

      # A consolidated beam changes with every full compile, its implementations or not.
      consolidated = Path.join(dir, "_build/test/lib/app/consolidated")
      File.mkdir_p!(consolidated)
      File.write!(Path.join(consolidated, "Elixir.Enumerable.beam"), "one")
      assert Cache.protocols(dir) == []

      n = System.unique_integer([:positive])
      ebin = Path.join(dir, "_build/test/lib/app/ebin")
      File.mkdir_p!(ebin)
      File.write!(Path.join(ebin, "Elixir.Junk.beam"), "not a beam")

      impl = fn source ->
        for {module, beam} <- Code.compile_string(source),
            do: File.write!(Path.join(ebin, "#{module}.beam"), beam)
      end

      impl.("""
      defprotocol JgProto#{n} do
        def f(x)
      end

      defimpl JgProto#{n}, for: Integer do
        def f(x), do: x
      end
      """)

      name = "JgProto#{n}"
      assert [{^name, one}] = Cache.protocols(dir)
      impl.("defimpl JgProto#{n}, for: Atom do\n  def f(x), do: x\nend\n")
      assert [{^name, two}] = Cache.protocols(dir)
      refute one == two
    end

    @tag :tmp
    test "sorts the types and the protocols, whatever order the beams are read in",
         %{tmp_dir: dir} do
      n = System.unique_integer([:positive])

      # An implementation's beam names its protocol and type in its `__impl__` attribute.
      write = fn app, module, impl ->
        ebin = Path.join(dir, "_build/test/lib/#{app}/ebin")
        File.mkdir_p!(ebin)

        source = """
        defmodule #{module} do
          Module.register_attribute(__MODULE__, :__impl__, persist: true)
          @__impl__ #{impl}
        end
        """

        for {module, beam} <- Code.compile_string(source),
            do: File.write!(Path.join(ebin, "#{module}.beam"), beam)
      end

      # Read app by app: List, Atom, then Integer.
      write.("a", "JgImpl#{n}.List", "[protocol: JgP#{n}.P0, for: List]")
      write.("b", "JgImpl#{n}.Atom", "[protocol: JgP#{n}.P0, for: Atom]")
      write.("c", "JgImpl#{n}.Integer", "[protocol: JgP#{n}.P0, for: Integer]")

      # More protocols than a small map holds, which keeps its keys in order. Only their
      # attribute is read, so each is built from its forms: 40 runs of Elixir's compiler
      # passed the test's timeout on a loaded host.
      ebin = Path.join(dir, "_build/test/lib/d/ebin")
      File.mkdir_p!(ebin)

      for i <- 1..40 do
        module = Module.concat("JgImpl#{n}", "Q#{i}")
        impl = [protocol: Module.concat("JgP#{n}", "P#{i}"), for: Atom]
        forms = [{:attribute, 1, :module, module}, {:attribute, 1, :__impl__, impl}]
        {:ok, ^module, beam} = :compile.forms(forms)
        File.write!(Path.join(ebin, "#{module}.beam"), beam)
      end

      protocols = Cache.protocols(dir)
      assert length(protocols) == 41
      assert protocols == Enum.sort(protocols)
      assert {"JgP#{n}.P0", Footprint.sha("Atom,Integer,List")} in protocols
    end
  end

  describe "load/2, write/2 and commits/1" do
    test "a written cache loads under the same globals only", %{root: root} do
      path = Path.join(root, "_build/juggernaut/cache/results")
      cache = recorded(root, "g1")
      assert Cache.write(path, cache) == :ok

      assert Cache.load(path, "g1") == cache
      assert Cache.load(path, "g2") == %Cache{globals: "g2"}
      assert Cache.load(Path.join(root, "missing.json"), "g1") == %Cache{globals: "g1"}
      assert Cache.commits(cache) == ["c0ffee"]
    end

    test "Shard.cached?/1 sees results under any globals, in either format", %{root: root} do
      path = Path.join(root, "_build/juggernaut/cache/results")
      refute Shard.cached?(path)
      File.mkdir_p!(path)
      File.write!(Path.join(path, "g-not-a-dir"), "")
      refute Shard.cached?(path)

      assert Cache.write(path, recorded(root, "g1")) == :ok
      assert Shard.cached?(path)

      File.rm_rf!(path)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path <> ".json", "{}")
      assert Shard.cached?(path)
    end

    test "a cache the file guard refuses is a sandbox error naming the cache (HOL-166)", %{
      root: root
    } do
      File.mkdir_p!(Path.join(root, "elsewhere"))
      path = Path.join([root, "elsewhere", "..", "results"])

      assert {:error, %Juggernaut.Error{category: "sandbox", details: details}} =
               Cache.write(path, recorded(root, "g1"))

      assert details.caller == "the cache"
      refute File.exists?(Path.join(root, "results"))
    end

    test "a file of another format is ignored", %{root: root} do
      path = Path.join(root, "results.json")
      File.write!(path, ~s({"format": 99, "globals": "g", "entries": {}}))
      assert Cache.load(path, "g") == %Cache{globals: "g"}
    end

    test "an unwritable path is an infrastructure error", %{root: root} do
      File.write!(Path.join(root, "blocker"), "")

      assert {:error, %{type: :infrastructure}} =
               Cache.write(Path.join(root, "blocker/c.json"), recorded(root))
    end

    test "commits are listed once each, sorted", %{root: root} do
      cache = recorded(root)
      [entry | _] = Map.values(cache.entries)

      cache =
        Cache.put(cache, %{
          "a" => %{entry | "commit" => "c2"},
          "b" => %{entry | "commit" => "c3"},
          "c" => %{entry | "commit" => "c1"}
        })

      assert Cache.commits(cache) == ["c0ffee", "c1", "c2", "c3"]
    end

    test "the cache is sharded by source file and a load of some files reads only theirs",
         %{root: root, mutants: m} do
      path = Path.join(root, "_build/juggernaut/cache/results")
      cache = recorded(root, "g1")
      [entry | _] = Map.values(cache.entries)
      cache = Cache.put(cache, %{"other" => %{entry | "file" => "lib/other.ex"}})
      assert Cache.write(path, cache) == :ok

      assert path |> Path.join("g-*/*.json") |> Path.wildcard() |> length() == 2
      assert Cache.load(path, "g1") == cache
      assert Map.keys(Cache.load(path, "g1", ["lib/other.ex"]).entries) == ["other"]

      assert Cache.load(path, "g1", ["lib/shop.ex"]).entries |> Map.keys() |> Enum.sort() ==
               Enum.sort([m.killed.key, m.survived.key])

      assert Cache.load(path, "g1", ["lib/none.ex"]).entries == %{}
    end

    test "a write of some files leaves the other shards as they were", %{root: root} do
      path = Path.join(root, "cache/results")
      cache = recorded(root, "g1")
      :ok = Cache.write(path, cache)
      [{key, entry} | _] = Enum.sort(cache.entries)
      moved = Cache.put(%Cache{globals: "g1"}, %{"new" => %{entry | "file" => "lib/new.ex"}})

      assert Cache.write(path, moved, ["lib/new.ex"]) == :ok
      loaded = Cache.load(path, "g1")
      assert loaded.entries[key] == entry
      assert loaded.entries["new"]["file"] == "lib/new.ex"
      assert map_size(loaded.entries) == 3
    end

    test "a write under new globals removes the old shards and the format 1 file",
         %{root: root} do
      path = Path.join(root, "cache/results")
      :ok = Cache.write(path, recorded(root, "g1"))
      File.write!(path <> ".json", ~s({"format": 1}))

      :ok = Cache.write(path, recorded(root, "g2"))
      assert path |> Path.join("g-*") |> Path.wildcard() |> length() == 1
      refute File.exists?(path <> ".json")
      assert Cache.load(path, "g1").entries == %{}
      assert map_size(Cache.load(path, "g2").entries) == 2
    end

    test "a shard holds each footprint hash and test reference once", %{root: root} do
      path = Path.join(root, "cache/results")
      cache = recorded(root, "g1")
      [entry | _] = Map.values(cache.entries)
      many = Map.new(1..50, &{"k#{&1}", entry})
      :ok = Cache.write(path, Cache.put(cache, many))

      [shard] = path |> Path.join("g-*/*.json") |> Path.wildcard()
      json = File.read!(shard)
      [{_file, %{"functions" => functions}} | _] = Enum.to_list(entry["footprint"])
      [{_key, hash} | _] = Enum.to_list(functions)
      assert length(String.split(json, hash)) == 2
      [%{"id" => test_id} | _] = entry["result"]["tests"]
      assert length(String.split(json, ~s("#{test_id}"))) == 2

      loaded = Cache.load(path, "g1")
      assert map_size(loaded.entries) == 52
      assert loaded.entries["k7"] == entry
    end

    test "a shard that does not decode is ignored", %{root: root} do
      path = Path.join(root, "cache/results")
      :ok = Cache.write(path, recorded(root, "g1"))
      [shard] = path |> Path.join("g-*/*.json") |> Path.wildcard()
      File.write!(shard, ~s({"format": 2, "globals": "g1", "sources": 1, "entries": {}}))
      assert Cache.load(path, "g1").entries == %{}
    end

    test "a write of some files writes only theirs, each once", %{root: root} do
      path = Path.join(root, "cache/results")
      cache = recorded(root, "g1")
      [entry | _] = Map.values(cache.entries)
      cache = Cache.put(cache, %{"other" => %{entry | "file" => "lib/other.ex"}})

      assert Cache.write(path, cache, ["lib/other.ex", "lib/other.ex"]) == :ok
      assert [_one] = path |> Path.join("g-*/*.json") |> Path.wildcard()
      assert Map.keys(Cache.load(path, "g1").entries) == ["other"]
    end

    test "a file with no entry left is written empty", %{root: root} do
      path = Path.join(root, "cache/results")
      cache = recorded(root, "g1")
      :ok = Cache.write(path, cache)

      assert Cache.write(path, %Cache{globals: "g1"}, ["lib/shop.ex"]) == :ok
      assert Cache.load(path, "g1").entries == %{}
    end

    test "a shard that cannot be written is the write's error, whatever the others did",
         %{root: root} do
      path = Path.join(root, "cache/results")
      cache = recorded(root, "g1")
      [entry | _] = Map.values(cache.entries)
      cache = Cache.put(cache, %{"other" => %{entry | "file" => "lib/other.ex"}})
      blocked = path |> Shard.dir("g1") |> Shard.path("lib/other.ex")
      File.mkdir_p!(Path.join(blocked, "in-the-way"))

      assert {:error, %{type: :infrastructure} = error} = Cache.write(path, cache)
      assert error.message =~ "cannot write #{blocked}: "
      assert Map.keys(Cache.load(path, "g1", ["lib/shop.ex"]).entries) |> length() == 2
    end

    test "an unwritable path is named in the error", %{root: root} do
      File.write!(Path.join(root, "blocker"), "")
      path = Path.join(root, "blocker/c.json")
      assert {:error, error} = Cache.write(path, recorded(root))
      assert error.message =~ "cannot write #{path}: "
      # A path to fix, not a cause a retry outlasts; nothing else in the details.
      assert {error.category, error.retry, error.details} == {"filesystem", false, %{}}
    end
  end

  describe "globals/4" do
    test "every file under priv/, dotfiles included, the fingerprint and index globals count",
         %{root: root} do
      base = Cache.globals(root, "fp", "ig", "data")
      assert base == Cache.globals(root, "fp", "ig", "data")
      refute Cache.globals(root, "fp2", "ig", "data") == base
      refute Cache.globals(root, "fp", "ig2", "data") == base
      refute Cache.globals(root, "fp", "ig", "data2") == base

      write!(root, "priv/.hidden", "x")
      hidden = Cache.globals(root, "fp", "ig", "data")
      refute hidden == base

      write!(root, "priv/.hidden", "y")
      refute Cache.globals(root, "fp", "ig", "data") == hidden
    end

    test "priv/1 lists each file with its content's SHA-256, and globals_of/4 is globals/4",
         %{root: root} do
      write!(root, "priv/b.txt", "b")
      write!(root, "priv/a/x.txt", "x")

      priv = Cache.priv(root)
      assert {"priv/b.txt", Footprint.sha("b")} in priv
      assert {"priv/a/x.txt", Footprint.sha("x")} in priv
      assert Enum.map(priv, &elem(&1, 0)) == Enum.sort(Enum.map(priv, &elem(&1, 0)))
      assert Cache.globals_of("fp", "ig", priv, "data") == Cache.globals(root, "fp", "ig", "data")

      assert Cache.globals_of("fp", "ig", priv, "data") ==
               Footprint.sha(:erlang.term_to_binary({"fp", "ig", priv, "data"}))
    end
  end

  test "misses/0 names every reason an entry may not stand, in order" do
    assert Cache.misses() == [:new, :boot, :weakened, :code, :tests, :coverage]
  end

  test "env_hashes/2 hashes each named variable once, sorted by name, an unset one as unset" do
    env = %{"B" => "1", "A" => "2"}

    assert Cache.env_hashes(env, ["B", "C", "A", "B"]) == [
             {"A", Footprint.sha("2")},
             {"B", Footprint.sha("1")},
             {"C", "unset"}
           ]
  end

  describe "data_digest/2" do
    test "changes with a data file's content, and tells a missing file apart", %{root: root} do
      write!(root, "data/limit.txt", "5\n")
      five = Cache.data_digest(root, ["data/limit.txt"])
      assert five == Cache.data_digest(root, ["data/limit.txt"])

      write!(root, "data/limit.txt", "10\n")
      ten = Cache.data_digest(root, ["data/limit.txt"])
      refute ten == five

      File.rm!(Path.join(root, "data/limit.txt"))
      refute Cache.data_digest(root, ["data/limit.txt"]) in [five, ten]
      refute Cache.data_digest(root, []) == Cache.data_digest(root, ["data/limit.txt"])

      assert Cache.data_digest(root, ["data/limit.txt"]) ==
               Footprint.sha(:erlang.term_to_binary([{"data/limit.txt", "missing"}]))
    end

    test "data_hashes/2 keeps each file's hash in order; digest/1 is data_digest/2's",
         %{root: root} do
      write!(root, "data/b.txt", "b")
      write!(root, "data/a.txt", "a")
      files = ["data/b.txt", "data/a.txt", "data/gone.txt"]

      hashes = Cache.data_hashes(root, files)

      assert hashes == [
               {"data/b.txt", Footprint.sha("b")},
               {"data/a.txt", Footprint.sha("a")},
               {"data/gone.txt", "missing"}
             ]

      assert Cache.digest(hashes) == Cache.data_digest(root, files)
      assert Cache.digest(hashes) == Footprint.sha(:erlang.term_to_binary(hashes))
    end
  end

  test "put/2 replaces an entry of the same key", %{root: root, mutants: m} do
    cache = recorded(root)
    replaced = Cache.put(cache, %{m.killed.key => %{"status" => "survived"}})
    assert replaced.entries[m.killed.key] == %{"status" => "survived"}
    assert map_size(replaced.entries) == 2
  end
end
