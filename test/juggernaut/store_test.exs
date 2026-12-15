defmodule Juggernaut.StoreTest do
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Coverage.Index
  alias Juggernaut.Error
  alias Juggernaut.Fixtures
  alias Juggernaut.Store
  alias Juggernaut.Store.History
  alias Juggernaut.Store.Layout
  alias Juggernaut.Store.Runs

  @moduletag :tmp

  defp prepare(%{tmp_dir: dir}) do
    {:ok, :created} = Layout.ensure(dir)
    :ok
  end

  test "root/1 is _build/juggernaut under the project" do
    assert Store.root("/p") == "/p/_build/juggernaut"
  end

  defp guard(dir), do: [root: dir, caller: "the test"]

  defp index_file(root), do: Layout.coverage_index_file(root)

  # A layout-less root holding only a readable coverage index, as CI restores it.
  defp index!(root) do
    File.mkdir_p!(Path.join(root, "coverage"))
    record = %{hash: "h", sources: %{}, keys: %{}, hit_sources: [], hits: %{}, us: 0}

    :ok =
      Index.write(index_file(root), %Index{globals: "g", files: %{"test/a_test.exs" => record}})
  end

  describe "write_atomic/3 and read_json/1" do
    test "writes through a temporary file and leaves none behind", %{tmp_dir: dir} do
      path = Path.join([dir, "a", "b.json"])
      assert Store.write_atomic(path, ~s({"format":1}), guard(dir)) == :ok
      assert Store.read_json(path) == {:ok, %{"format" => 1}}
      assert File.ls!(Path.dirname(path)) == ["b.json"]
    end

    test "mode: gives the file its mode before the contents are written" do
      dir = Juggernaut.TestPaths.unique_tmp("store-mode")
      on_exit(fn -> File.rm_rf!(dir) end)
      path = Path.join(dir, "secret")

      assert Store.write_atomic(path, "s3cret", [mode: 0o600] ++ guard(dir)) == :ok
      assert File.read!(path) == "s3cret"
      assert Bitwise.band(File.stat!(path).mode, 0o777) == 0o600
      assert File.ls!(dir) == ["secret"]
    end

    test "a parent that is a file is an error, leaving nothing behind", %{tmp_dir: dir} do
      parent = Path.join(dir, "file")
      File.write!(parent, "")

      assert {:error, _} =
               Store.write_atomic(Path.join(parent, "f"), "x", [mode: 0o600] ++ guard(dir))

      assert File.ls!(dir) == ["file"]
    end

    test "a failed rename removes the temporary file", %{tmp_dir: dir} do
      target = Path.join(dir, "target")
      File.mkdir_p!(Path.join(target, "occupied"))
      assert {:error, _} = Store.write_atomic(target, "x", guard(dir))
      assert File.ls!(dir) == ["target"]
    end

    test "read errors and invalid JSON are reported, not raised", %{tmp_dir: dir} do
      assert {:error, "cannot read " <> _} = Store.read_json(Path.join(dir, "missing.json"))
      path = Path.join(dir, "bad.json")
      File.write!(path, "{nope")
      assert {:error, "invalid JSON in " <> _} = Store.read_json(path)
    end
  end

  describe "Layout.ensure/2" do
    test "creates a store, then finds it current", %{tmp_dir: dir} do
      root = Path.join(dir, "juggernaut")
      assert Layout.ensure(root) == {:ok, :created}
      assert File.read!(Layout.layout_file(root)) == "1\n"
      assert Layout.ensure(root) == {:ok, :current}
    end

    test "moves a store of another layout aside and starts fresh", %{tmp_dir: dir} do
      root = Path.join(dir, "juggernaut")
      File.mkdir_p!(root)
      File.write!(Layout.layout_file(root), "0\n")
      File.write!(Path.join(root, "old.txt"), "keep me")

      assert {:ok, {:moved, old}} = Layout.ensure(root, ~U[2026-11-23 15:00:00Z])
      assert old == root <> "-old-20261123T150000Z"
      assert File.read!(Path.join(old, "old.txt")) == "keep me"
      assert File.ls!(root) == ["LAYOUT"]
    end

    test "a directory with content but no LAYOUT is moved aside", %{tmp_dir: dir} do
      root = Path.join(dir, "juggernaut")
      File.mkdir_p!(root)
      File.write!(Path.join(root, "stray"), "")
      assert {:ok, {:moved, _old}} = Layout.ensure(root, ~U[2026-11-23 15:00:00Z])
    end

    # HOL-320: CI restores only the coverage index (`coverage/`) into an empty `_build`.
    test "adopts a store of directories it knows, with an index that reads", %{tmp_dir: dir} do
      root = Path.join(dir, "juggernaut")
      index!(root)
      others = ~w(advise cache history report runs)
      for name <- others, do: File.mkdir_p!(Path.join(root, name))

      assert Layout.ensure(root, ~U[2026-11-23 15:00:00Z]) == {:ok, :adopted}
      assert File.read!(Layout.layout_file(root)) == "1\n"

      assert Enum.sort(File.ls!(root)) == [
               "LAYOUT",
               "advise",
               "cache",
               "coverage",
               "history",
               "report",
               "runs"
             ]

      assert %Index{files: %{"test/a_test.exs" => _}} = Index.read(index_file(root))
      assert File.ls!(dir) == ["juggernaut"]
      assert Layout.ensure(root) == {:ok, :current}
    end

    test "adopts nothing else, and only with a readable index",
         %{tmp_dir: dir} do
      moved = fn name, setup ->
        root = Path.join([dir, name, "juggernaut"])
        setup.(root)
        assert {:ok, {:moved, old}} = Layout.ensure(root, ~U[2026-11-23 15:00:00Z]), name
        assert File.ls!(root) == ["LAYOUT"], name
        old
      end

      moved.("stray-file", fn root ->
        index!(root)
        File.write!(Path.join(root, "stray"), "")
      end)

      moved.("foreign-dir", fn root ->
        index!(root)
        File.mkdir_p!(Path.join(root, "mine"))
      end)

      # Not proven whole without what sits beside them: `sandbox.json`, and a live server.
      for name <- ~w(sandbox sandbox_deps server) do
        moved.(name, fn root ->
          index!(root)
          File.mkdir_p!(Path.join(root, name))
        end)
      end

      moved.("lock-file", fn root ->
        index!(root)
        File.write!(Layout.lock_file(root), "")
      end)

      moved.("undecodable", fn root ->
        File.mkdir_p!(Path.join(root, "coverage"))
        File.write!(index_file(root), "not an index")
      end)

      moved.("other-format", fn root ->
        File.mkdir_p!(Path.join(root, "coverage"))

        File.write!(
          index_file(root),
          :erlang.term_to_binary({:juggernaut_coverage_index, 3, %{}})
        )
      end)

      moved.("no-index", fn root ->
        File.mkdir_p!(Path.join(root, "coverage"))
        File.write!(Layout.coverage_warm_file(root), "")
      end)

      moved.("no-coverage", fn root -> File.mkdir_p!(Path.join(root, "history")) end)

      moved.("coverage-file", fn root ->
        File.mkdir_p!(root)
        File.write!(Path.join(root, "coverage"), "")
      end)

      # What was moved aside is kept whole, the index with it.
      old =
        moved.("kept", fn root ->
          index!(root)
          File.mkdir_p!(Path.join(root, "x"))
        end)

      assert %Index{} = Index.read(index_file(old))
    end

    # What 0.6.0 moved aside and ran on must not become a run that cannot write its index.
    test "moves aside a coverage directory that is a link, or that it cannot write", %{
      tmp_dir: dir
    } do
      linked = Path.join([dir, "linked", "juggernaut"])
      index!(Path.join(dir, "ci-cache"))
      File.mkdir_p!(linked)
      File.ln_s!(Path.join([dir, "ci-cache", "coverage"]), Path.join(linked, "coverage"))
      assert {:ok, {:moved, old}} = Layout.ensure(linked, ~U[2026-11-23 15:00:00Z])
      assert Layout.moved_index({:moved, old}) == index_file(old)

      # Every file of coverage/ itself: an index or a warm file that is a link is not.
      linked_file = Path.join([dir, "linked-file", "juggernaut"])
      index!(linked_file)
      File.write!(Path.join(dir, "warm.etf"), "")
      File.ln_s!(Path.join(dir, "warm.etf"), Layout.coverage_warm_file(linked_file))
      refute Layout.adoptable?(linked_file)

      # Root may write anywhere, so what cannot be written is asked of a stat.
      locked = Path.join([dir, "locked", "juggernaut"])
      index!(locked)

      stat = fn path ->
        with {:ok, stat} <- File.lstat(path), do: {:ok, %{stat | access: :read}}
      end

      refute Layout.adoptable?(locked, stat)
      assert Layout.adoptable?(locked)
    end

    test "moved_index/1 names only an index a store moved aside held", %{tmp_dir: dir} do
      for outcome <- [:created, :current, :adopted],
          do: assert(Layout.moved_index(outcome) == nil)

      assert Layout.moved_index({:moved, dir}) == nil
      index!(dir)
      assert Layout.moved_index({:moved, dir}) == index_file(dir)
    end

    test "stores moved aside within one second get numbered names", %{tmp_dir: dir} do
      root = Path.join(dir, "juggernaut")

      moved =
        for n <- 1..3 do
          File.mkdir_p!(root)
          File.write!(Layout.layout_file(root), "0\n")
          File.write!(Path.join(root, "store.txt"), "store #{n}")
          assert {:ok, {:moved, old}} = Layout.ensure(root, ~U[2026-11-23 15:00:00Z])
          old
        end

      base = root <> "-old-20261123T150000Z"
      assert moved == [base, base <> "-2", base <> "-3"]
      contents = Enum.map(moved, &File.read!(Path.join(&1, "store.txt")))
      assert contents == ["store 1", "store 2", "store 3"]
    end

    test "a store that cannot be created is an infrastructure error", %{tmp_dir: dir} do
      File.write!(Path.join(dir, "afile"), "")
      root = Path.join([dir, "afile", "juggernaut"])

      assert {:error, %Error{type: :infrastructure} = error} = Layout.ensure(root)
      assert error.message =~ ~r/\Acannot prepare #{Regex.escape(root)}: [a-z ]+\z/
      assert {error.category, error.retry} == {"filesystem", false}
      assert error.details == %{path: root}
    end

    test "names every documented path", %{tmp_dir: _dir} do
      root = "/r"
      assert Layout.history_file(root) == "/r/history/runs.ndjson"
      assert Layout.run_file(root, "id") == "/r/runs/id/run.json"
      assert Layout.mutants_file(root, "id") == "/r/runs/id/mutants.ndjson"
      assert Layout.events_file(root, "id") == "/r/runs/id/events.ndjson"
      assert Layout.mte_file(root, "id") == "/r/runs/id/mutation.json"
      assert Layout.harness_log(root, "id") == "/r/runs/id/harness.log"
      assert Layout.report_file(root) == "/r/report/index.html"
      assert Layout.cache_file(root) == "/r/cache/results"
      assert Layout.sandbox_dir(root) == "/r/sandbox"
      assert Layout.server_dir(root) == "/r/server"
      assert Layout.lock_file(root) == "/r/lock"
      assert Layout.coverage_index_file(root) == "/r/coverage/index.etf"
      assert Layout.coverage_warm_file(root) == "/r/coverage/warm.etf"
      assert Layout.version() == "1"
    end
  end

  describe "Layout.check/1 and the writers" do
    test "a prepared store passes; a missing, empty, foreign or old one is refused", %{
      tmp_dir: dir
    } do
      store = Path.join(dir, "store")
      assert {:error, %Error{type: :infrastructure} = missing} = Layout.check(store)

      assert missing.message ==
               "#{store} is not a store of layout 1 (it is missing or empty); " <>
                 "Juggernaut.Store.Layout.ensure/1 prepares it"

      assert {missing.category, missing.retry} == {"filesystem", false}
      assert missing.details == %{path: store}

      {:ok, :created} = Layout.ensure(store)
      assert Layout.check(store) == :ok

      File.write!(Layout.layout_file(store), "0\n")
      assert {:error, old} = Layout.check(store)
      assert old.message =~ ~s{(it has layout "0")}

      File.rm!(Layout.layout_file(store))
      File.write!(Path.join(store, "lock"), "")
      assert {:error, foreign} = Layout.check(store)
      assert foreign.message =~ "(it has no LAYOUT file)"
    end

    test "each writer refuses an unprepared store, so ensure/1 never moves fresh data aside",
         %{tmp_dir: dir} do
      run = Fixtures.run()

      for write <- [&Runs.write(&1, run), &History.append(&1, run)] do
        root = Path.join(dir, "store-#{System.unique_integer([:positive])}")
        File.mkdir_p!(root)
        assert {:error, %Error{type: :infrastructure} = error} = write.(root)
        assert error.message =~ "Juggernaut.Store.Layout.ensure/1 prepares it"
        assert File.ls!(root) == []
      end
    end

    test "writes after ensure/1 stay in the store a later ensure/1 finds current", %{
      tmp_dir: dir
    } do
      {:ok, :created} = Layout.ensure(dir)
      :ok = History.append(dir, Fixtures.run())
      :ok = Runs.write(dir, Fixtures.run())

      assert Layout.ensure(dir) == {:ok, :current}
      assert %{records: [_]} = History.read(dir)
      assert Runs.list(dir) == [Fixtures.run().id]
    end
  end

  describe "Runs" do
    setup :prepare

    test "a run round trips through the store, mutants and results included", %{tmp_dir: dir} do
      run = Fixtures.run()
      assert Runs.write(dir, run) == :ok
      assert Runs.load(dir, {:id, run.id}) == {:ok, run}
      assert Runs.load(dir, run.id) == {:ok, run}
      assert Runs.load(dir, {:latest, 0}) == {:ok, run}
    end

    test "list/1 is newest first and resolve/2 handles latest~N", %{tmp_dir: dir} do
      older = Fixtures.run(id: "20261122T000000Z-0001")
      newer = Fixtures.run(id: "20261123T000000Z-0002")
      :ok = Runs.write(dir, older)
      :ok = Runs.write(dir, newer)
      File.mkdir_p!(Path.join(Layout.runs_dir(dir), "not-a-run"))

      assert Runs.list(dir) == [newer.id, older.id]
      assert Runs.resolve(dir, {:latest, 1}) == {:ok, older.id}

      assert {:error, %{type: :usage, message: "no run latest~2: fewer than 3 runs recorded"}} =
               Runs.resolve(dir, {:latest, 2})
    end

    test "no runs, an unknown id and a missing directory are usage errors", %{tmp_dir: dir} do
      assert Runs.list(dir) == []

      assert {:error, %{type: :usage, message: "no runs recorded yet"}} =
               Runs.load(dir, {:latest, 0})

      assert {:error, %{type: :usage, message: "unknown run nope"}} = Runs.load(dir, "nope")
    end

    test "load_scored/1 skips runs that ended in an infrastructure error", %{tmp_dir: dir} do
      assert {:error, %{type: :usage, message: "no scored run recorded yet"}} =
               Runs.load_scored(dir)

      scored = Fixtures.run(id: "20261122T000000Z-0001")
      error_summary = %{scored.summary | verdict: :error, exit_code: 3, error: "probe failed"}
      failed = Fixtures.run(id: "20261123T000000Z-0002", summary: error_summary, results: %{})

      :ok = Runs.write(dir, failed)

      assert {:error, %{type: :usage, message: "no scored run recorded yet"}} =
               Runs.load_scored(dir)

      :ok = Runs.write(dir, scored)
      # `latest` is still the failed run; the scored one is the older run.
      assert {:ok, %{id: "20261123T000000Z-0002"}} = Runs.load(dir, {:latest, 0})
      assert Runs.load_scored(dir) == {:ok, scored}
    end

    test "load_scored/1 reads a complete run whose verdict is error from a harness_error",
         %{tmp_dir: dir} do
      older = Fixtures.run(id: "20261122T000000Z-0001")
      broken = "Grant.check/2:relational:4be1c09"

      results =
        Map.update!(older.results, broken, &%{&1 | status: :harness_error, killed_by: nil})

      summary = %{older.summary | verdict: :error, exit_code: 3, error: nil}
      newer = Fixtures.run(id: "20261123T000000Z-0002", summary: summary, results: results)

      :ok = Runs.write(dir, older)
      :ok = Runs.write(dir, newer)

      assert {:ok, %{id: "20261123T000000Z-0002", results: loaded}} = Runs.load_scored(dir)
      assert loaded[broken].status == :harness_error
      assert map_size(loaded) == map_size(older.results)
    end

    test "load_scored/1 passes over a newer run whose run.json cannot be read", %{tmp_dir: dir} do
      scored = Fixtures.run(id: "20261122T000000Z-0001")
      :ok = Runs.write(dir, scored)

      broken = Layout.run_file(dir, "20261123T000000Z-0002")
      File.mkdir_p!(Path.dirname(broken))
      File.write!(broken, "{not json")

      assert {:ok, "20261123T000000Z-0002"} = Runs.resolve(dir, {:latest, 0})
      assert Runs.load_scored(dir) == {:ok, scored}
    end

    test "a run of another format is refused with both formats named", %{tmp_dir: dir} do
      run = Fixtures.run()
      :ok = Runs.write(dir, run)
      path = Layout.run_file(dir, run.id)

      File.write!(
        path,
        path |> File.read!() |> Jason.decode!() |> Map.put("format", 2) |> Jason.encode!()
      )

      assert {:error, %{message: message}} = Runs.load(dir, run.id)
      assert message == "run #{run.id} has format 2; this Juggernaut reads format 1"
    end

    test "a corrupt mutants line names the line", %{tmp_dir: dir} do
      run = Fixtures.run()
      :ok = Runs.write(dir, run)
      File.write!(Layout.mutants_file(dir, run.id), "{\"format\":9,\"mutant\":{}}\n", [:append])

      assert {:error, %{type: :usage, message: message}} = Runs.load(dir, run.id)
      assert message == "run #{run.id} mutants line 7: unknown format"
    end

    test "invalid JSON in run.json or in a mutants line is a usage error", %{tmp_dir: dir} do
      run = Fixtures.run()
      :ok = Runs.write(dir, run)
      File.write!(Layout.mutants_file(dir, run.id), "{oops\n")
      assert {:error, %{message: "run " <> _ = message}} = Runs.load(dir, run.id)
      assert message =~ "mutants line 1"

      File.write!(Layout.run_file(dir, run.id), "{oops")
      assert {:error, %{message: "cannot read run " <> _}} = Runs.load(dir, run.id)
    end

    test "a run.json that does not decode is a usage error", %{tmp_dir: dir} do
      run = Fixtures.run()
      :ok = Runs.write(dir, run)
      File.write!(Layout.run_file(dir, run.id), ~s({"format":1,"id":"x","lane":"warp"}))
      assert {:error, %{message: message}} = Runs.load(dir, run.id)
      assert message =~ "cannot decode run"
    end

    test "a run whose mutants.ndjson is missing is an error, not an empty run", %{
      tmp_dir: dir
    } do
      run = Fixtures.run()
      :ok = Runs.write(dir, run)
      File.rm!(Layout.mutants_file(dir, run.id))

      assert {:error, %{type: :usage, message: message}} = Runs.load(dir, run.id)
      assert message == "run #{run.id} has no mutants.ndjson; its files are incomplete"
    end

    test "a write that fails on the mutants leaves no run behind", %{tmp_dir: dir} do
      run = Fixtures.run()
      File.mkdir_p!(Path.join(Layout.mutants_file(dir, run.id), "occupied"))

      assert {:error, %{type: :infrastructure}} = Runs.write(dir, run)
      refute File.exists?(Layout.run_file(dir, run.id))
      assert Runs.list(dir) == []
    end

    test "a run with no mutants writes an empty mutants file and loads", %{tmp_dir: dir} do
      run = Fixtures.run(mutants: [], results: %{})
      :ok = Runs.write(dir, run)
      assert File.read!(Layout.mutants_file(dir, run.id)) == ""
      assert {:ok, %{mutants: [], results: results}} = Runs.load(dir, run.id)
      assert results == %{}
    end

    test "an unwritable store is an infrastructure error", %{tmp_dir: dir} do
      File.write!(Path.join(dir, "runs"), "a file where a directory should be")
      run = Fixtures.run()
      assert {:error, %Error{type: :infrastructure} = error} = Runs.write(dir, run)
      assert error.message == "cannot write run #{run.id}: not a directory"
      assert {error.category, error.retry, error.details} == {"filesystem", false, %{}}
    end

    test "run.json is written pretty, for people who read it", %{tmp_dir: dir} do
      run = Fixtures.run()
      :ok = Runs.write(dir, run)
      json = File.read!(Layout.run_file(dir, run.id))
      assert String.starts_with?(json, "{\n  \"")
    end
  end

  describe "History" do
    setup :prepare

    test "record/1 has every documented field", %{tmp_dir: _dir} do
      record = History.record(Fixtures.run())

      assert record["format"] == 1
      assert record["run_id"] == "20261123T150102Z-7f3a"
      assert record["actor"] == "agent:builder-3"
      assert record["base"] == "main"
      assert record["lane"] == "gate"
      assert record["scope"] == "changed"
      assert record["dirty"] == true
      assert record["juggernaut"] == Juggernaut.version()
      assert record["phases"] |> hd() == %{"name" => "config", "ms" => 12}
      assert record["counts"]["killed"] == 2
      assert record["verdict"] == "incomplete"
      assert record["exit_code"] == 1
      assert record["error"] == nil

      assert record["reused"] == %{
               "results" => 1,
               "recorded_ms" => 3020,
               "miss" => %{
                 "globals" => nil,
                 "mutants" => %{"new" => 3, "code" => 1},
                 "unkeyed" => []
               }
             }

      assert record["recycles"] == 2

      assert record["selection"] == %{
               "tests" => 2,
               "file" => 1,
               "suite" => 0,
               "warm_first" => 0,
               "boot" => 0
             }

      expected =
        ~w(format run_id started_at finished_at actor commit dirty dirty_hash base lane scope argv
           config_fingerprint juggernaut elixir otp seed workers phases counts kill_kinds score
           verdict exit_code error reused recycles selection)

      assert Enum.sort(Map.keys(record)) == Enum.sort(expected)
    end

    test "a run without a summary records null summary fields", %{tmp_dir: _dir} do
      record = History.record(Fixtures.run(summary: nil))
      assert record["verdict"] == nil
      assert record["counts"] == nil
    end

    test "append/2 adds one line per run and read/1 returns them oldest first", %{tmp_dir: dir} do
      :ok = History.append(dir, Fixtures.run(id: "20261122T000000Z-0001"))
      :ok = History.append(dir, Fixtures.run(id: "20261123T000000Z-0002"))

      assert dir
             |> Layout.history_file()
             |> File.read!()
             |> String.split("\n", trim: true)
             |> length() == 2

      assert %{records: [a, b], skipped: []} = History.read(dir)
      assert a["run_id"] == "20261122T000000Z-0001"
      assert b["run_id"] == "20261123T000000Z-0002"
    end

    test "read/1 skips unknown formats, foreign objects and invalid lines with reasons", %{
      tmp_dir: dir
    } do
      :ok = History.append(dir, Fixtures.run())
      path = Layout.history_file(dir)
      File.write!(path, ~s({"format":2,"run_id":"x"}\n[1]\n{oops\n\n), [:append])

      assert %{records: [record], skipped: skipped} = History.read(dir)
      assert record["run_id"] == "20261123T150102Z-7f3a"

      assert skipped == [
               %{line: 2, reason: "unknown format 2"},
               %{line: 3, reason: "not a history record"},
               %{line: 4, reason: "invalid JSON"}
             ]
    end

    test "an append after a torn last line starts a new line and keeps its record", %{
      tmp_dir: dir
    } do
      :ok = History.append(dir, Fixtures.run(id: "20261122T000000Z-0001"))
      File.write!(Layout.history_file(dir), ~s({"format":1,"run_id":"torn), [:append])
      :ok = History.append(dir, Fixtures.run(id: "20261123T000000Z-0002"))

      assert %{records: [a, b], skipped: [%{line: 2, reason: "invalid JSON"}]} =
               History.read(dir)

      assert a["run_id"] == "20261122T000000Z-0001"
      assert b["run_id"] == "20261123T000000Z-0002"
    end

    test "a missing history is empty", %{tmp_dir: dir} do
      assert History.read(dir) == %{records: [], skipped: []}
    end

    test "an unwritable history is an infrastructure error", %{tmp_dir: dir} do
      File.write!(Path.join(dir, "history"), "not a directory")
      assert {:error, %Error{type: :infrastructure} = error} = History.append(dir, Fixtures.run())
      assert error.message =~ ~r/\Acannot append history: [a-z ]+\z/
      assert {error.category, error.retry, error.details} == {"filesystem", false, %{}}
    end
  end
end
