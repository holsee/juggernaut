defmodule Juggernaut.Store.CodecTest do
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Error
  alias Juggernaut.Fixtures
  alias Juggernaut.Result
  alias Juggernaut.Store.Codec
  alias Juggernaut.Store.Layout
  alias Juggernaut.Store.Runs

  defp round_trip(kind, struct) do
    json = struct |> Codec.encode() |> Jason.encode!() |> Jason.decode!()
    assert {:ok, decoded} = Codec.decode(kind, json)
    decoded
  end

  test "every mutant and result of the fixture survives a JSON round trip" do
    run = Fixtures.run()

    for mutant <- run.mutants, do: assert(round_trip(:mutant, mutant) == mutant)
    for {_id, result} <- run.results, do: assert(round_trip(:result, result) == result)
  end

  test "a kill's test lane round trips; a result recorded before test lanes has none" do
    result = %Result{
      mutant_id: "m",
      status: :killed,
      kill_kind: :assertion,
      test_lane: :integration
    }

    assert round_trip(:result, result) == result

    old =
      result |> Codec.encode() |> Map.delete("test_lane") |> Jason.encode!() |> Jason.decode!()

    assert {:ok, %Result{test_lane: nil}} = Codec.decode(:result, old)
  end

  test "a run survives a JSON round trip without its mutants and results" do
    run = Fixtures.run()
    assert round_trip(:run, run) == %{run | mutants: [], results: %{}}
  end

  test "a summary's triage claims and weakening findings round trip; old runs have none" do
    summary = %{
      Fixtures.run().summary
      | triage_claims: [%{"id" => "a", "state" => "applies"}],
        weakening: [
          %{"kind" => "skip_tag", "file" => "test/a_test.exs", "detail" => nil, "commit" => "c"}
        ]
    }

    assert round_trip(:summary, summary) == summary

    older = summary |> Codec.encode() |> Map.delete("weakening")
    assert {:ok, %{weakening: []}} = Codec.decode(:summary, older)
  end

  test "what a summary's new ignores were compared with round trips; old runs have none" do
    since = %{"commit" => "1a2b3c4", "basis" => "run", "run_id" => "20261123T150102Z-7f3a"}
    summary = %{Fixtures.run().summary | new_ignores: [], new_ignores_since: since}

    encoded = summary |> Codec.encode() |> Jason.encode!() |> Jason.decode!()
    assert encoded["new_ignores_since"] == since
    assert Codec.decode(:summary, encoded) == {:ok, summary}

    # A run that had nothing to compare with says so with a null.
    none = %{summary | new_ignores_since: nil}
    assert %{"new_ignores_since" => nil} = encoded = Codec.encode(none)
    assert {:ok, %{new_ignores_since: nil}} = Codec.decode(:summary, encoded)

    # 0.6.0 and earlier wrote no such key: their empty list says nothing.
    older = Map.delete(encoded, "new_ignores_since")
    assert {:ok, %{new_ignores: [], new_ignores_since: nil}} = Codec.decode(:summary, older)

    assert {:error, message} =
             Codec.decode(:summary, Map.put(encoded, "new_ignores_since", "1a2b3c4"))

    assert message =~ "new_ignores_since"
  end

  test "a summary keeps the timeouts setting it was scored with; old runs have none" do
    summary = %{Fixtures.run().summary | timeouts: :survived}
    assert Codec.encode(summary)["timeouts"] == "survived"
    assert round_trip(:summary, summary) == summary

    older = summary |> Codec.encode() |> Map.delete("timeouts")
    assert {:ok, %{timeouts: nil}} = Codec.decode(:summary, older)

    assert {:error, _message} =
             Codec.decode(:summary, Map.put(Codec.encode(summary), "timeouts", "sometimes"))
  end

  test "a result's boot clocks round trip; older results have none" do
    boots = [%{project: 1, setup: 2, start: 3, tests: 4, ready: 5}, %{start: 6}]
    result = %Juggernaut.Result{mutant_id: "m", status: :killed, kill_kind: :boot, boots: boots}

    assert Codec.encode(result)["boots"] == [
             Map.new(hd(boots), fn {k, v} -> {Atom.to_string(k), v} end),
             %{"start" => 6}
           ]

    assert round_trip(:result, result) == result

    older = result |> Codec.encode() |> Map.delete("boots")
    assert {:ok, %{boots: []}} = Codec.decode(:result, older)

    for bad <- [[%{"warmup" => 1}], [%{"start" => -1}]] do
      assert {:error, _message} =
               Codec.decode(:result, Map.put(Codec.encode(result), "boots", bad))
    end
  end

  test "an unproven result's origin round trips; an older one's is read from its signals" do
    for origin <- [:build, :signal, :timeout] do
      result = %Juggernaut.Result{mutant_id: "m", status: :unproven, origin: origin}
      assert Codec.encode(result)["origin"] == Atom.to_string(origin)
      assert round_trip(:result, result) == result
    end

    killed = %Juggernaut.Result{mutant_id: "m", status: :killed, kill_kind: :assertion}
    assert Codec.encode(killed)["origin"] == nil
    assert round_trip(:result, killed) == killed

    # Before 0.6.0 an unproven result with deaths by signal was left by them, and one
    # without by the build; any other status has no origin.
    older = fn result -> result |> Codec.encode() |> Map.delete("origin") end
    signal = %Juggernaut.Result{mutant_id: "m", status: :unproven, signals: ["SIGKILL"]}
    build = %Juggernaut.Result{mutant_id: "m", status: :unproven, reason: "budget"}
    assert {:ok, %{origin: :signal}} = Codec.decode(:result, older.(signal))
    assert {:ok, %{origin: :build}} = Codec.decode(:result, older.(build))
    assert {:ok, %{origin: nil}} = Codec.decode(:result, older.(killed))

    assert {:error, _} =
             Codec.decode(:result, %{Codec.encode(build) | "origin" => "cosmic_ray"})
  end

  test "a result's and a summary's deaths by signal round trip; older records have none" do
    result = %Juggernaut.Result{
      mutant_id: "m",
      status: :unproven,
      signals: ["SIGKILL", "SIGTERM"],
      origin: :signal
    }

    assert Codec.encode(result)["signals"] == ["SIGKILL", "SIGTERM"]
    assert round_trip(:result, result) == result
    older = result |> Codec.encode() |> Map.delete("signals")
    assert {:ok, %{signals: []}} = Codec.decode(:result, older)

    summary = %{Fixtures.run().summary | signal_deaths: %{"SIGKILL" => 2}}
    assert Codec.encode(summary)["signal_deaths"] == %{"SIGKILL" => 2}
    assert round_trip(:summary, summary) == summary
    older = summary |> Codec.encode() |> Map.delete("signal_deaths")
    assert {:ok, %{signal_deaths: %{}}} = Codec.decode(:summary, older)
  end

  test "an advisory summary round trips; missing durations and reuse counts read as 0" do
    summary = %{Fixtures.run().summary | advisory?: true}
    assert Codec.encode(summary)["advisory"] == true
    assert round_trip(:summary, summary) == summary

    bare =
      summary
      |> Codec.encode()
      |> Map.drop(["advisory", "wall_ms"])
      |> Map.put("reused", %{})

    assert {:ok, %{advisory?: false, wall_ms: 0, reused: %{results: 0, recorded_ms: 0}}} =
             Codec.decode(:summary, bare)

    result = %Juggernaut.Result{mutant_id: "m", status: :survived, duration_ms: 7}
    older = result |> Codec.encode() |> Map.delete("duration_ms")
    assert {:ok, %{duration_ms: 0}} = Codec.decode(:result, older)
  end

  test "a control failure round trips; older results have none" do
    why = %{
      "status" => "timeout",
      "message" => "the control passed its deadline while running test/a_test.exs:3",
      "tests" => [],
      "failures" => [],
      "running" => ["test/a_test.exs:3"]
    }

    result = %Juggernaut.Result{mutant_id: "m", status: :harness_error, control_failure: why}
    assert Codec.encode(result)["control_failure"] == why
    assert round_trip(:result, result) == result
    older = result |> Codec.encode() |> Map.delete("control_failure")
    assert {:ok, %{control_failure: nil}} = Codec.decode(:result, older)

    assert {:error, _message} =
             Codec.decode(:result, Map.put(Codec.encode(result), "control_failure", "late"))
  end

  test "a run's boot-set record round trips; older runs have none" do
    lane = %{
      boot_set: 9,
      warm_tried: 6,
      warm_killed: 5,
      warm_ms: 1_234,
      boot_lane: 9,
      strike_killed: 4,
      concurrency: 2,
      reason: "2 at once",
      warm: %{"Client.backoff/1:integer:0a91c3e" => %{status: :killed, hash: "h1"}}
    }

    run = Fixtures.run(boot_lane: lane)
    assert Codec.encode(run)["boot_lane"]["warm_killed"] == 5
    assert Codec.encode(run)["boot_lane"]["strike_killed"] == 4
    assert round_trip(:run, run).boot_lane == lane
    assert round_trip(:run, Fixtures.run()).boot_lane == nil

    broken = run |> Codec.encode() |> put_in(["boot_lane", "boot_set"], -1)
    assert {:error, _message} = Codec.decode(:run, broken)

    for warm <- [
          %{"m" => %{"status" => "pending", "hash" => "h"}},
          %{"m" => %{"status" => "killed"}},
          []
        ] do
      broken = run |> Codec.encode() |> put_in(["boot_lane", "warm"], warm)
      assert {:error, _message} = Codec.decode(:run, broken), inspect(warm)
    end
  end

  test "a boot-set record from before warm kills were strikes reads its settled count" do
    encoded = Codec.encode(Fixtures.run())

    old = %{
      "boot_set" => 9,
      "warm_tried" => 6,
      "warm_settled" => 5,
      "warm_ms" => 1_234,
      "boot_lane" => 4,
      "concurrency" => 2,
      "reason" => "2 at once"
    }

    assert {:ok, run} = Codec.decode(:run, Map.put(encoded, "boot_lane", old))
    assert %{warm_killed: 5, strike_killed: 0, boot_lane: 4, warm: warm} = run.boot_lane
    assert warm == %{}
    refute Map.has_key?(run.boot_lane, :warm_settled)
  end

  test "a summary's cache miss and what it wrote round trip; older runs have neither" do
    summary = Fixtures.run().summary
    assert round_trip(:summary, summary) == summary
    assert summary.cache_written.reason =~ "not clean"

    old =
      summary
      |> Codec.encode()
      |> Map.delete("cache_written")
      |> update_in(["reused"], &Map.delete(&1, "miss"))

    assert {:ok, %{cache_written: nil, reused: %{miss: nil}}} = Codec.decode(:summary, old)
  end

  test "a miss names why, and the path dependencies in no key; older runs name none" do
    summary = Fixtures.run().summary

    miss = %{
      summary.reused.miss
      | globals: "data files changed: a.txt",
        unkeyed: ["../../ext/shared"]
    }

    summary = %{summary | reused: %{summary.reused | miss: miss}}
    assert round_trip(:summary, summary) == summary

    old = summary |> Codec.encode() |> update_in(["reused", "miss"], &Map.delete(&1, "unkeyed"))
    assert {:ok, %{reused: %{miss: %{unkeyed: []}}}} = Codec.decode(:summary, old)
  end

  test "a scope that adds the core round trips; older runs read core as false" do
    run = %{Fixtures.run() | scope: %{kind: :since, ref: "v1", files: [], core: true}}
    assert round_trip(:run, run).scope == run.scope

    old = run |> Codec.encode() |> update_in(["scope"], &Map.delete(&1, "core"))
    assert {:ok, %{scope: %{core: false}}} = Codec.decode(:run, old)

    # A scope made before the core was known to it is encoded as not core.
    bare = %{run | scope: %{kind: :full, ref: nil, files: []}}
    assert Codec.encode(bare)["scope"]["core"] == false
  end

  test "a scope's unmatched core patterns round trip; a run without any has none" do
    scope = %{kind: :files, ref: nil, files: ["lib/a.ex"], core: false, unmatched_core: ["X.*"]}
    run = %{Fixtures.run() | scope: scope}
    assert round_trip(:run, run).scope == scope
    refute Map.has_key?(round_trip(:run, Fixtures.run()).scope, :unmatched_core)
  end

  test "a scope.s unscored core files round trip; a run without any has none" do
    scope = %{
      kind: :files,
      ref: nil,
      files: ["lib/a.ex"],
      core: false,
      unscored_core: ["lib/s.ex"]
    }

    run = %{Fixtures.run() | scope: scope}
    assert round_trip(:run, run).scope == scope
    refute Map.has_key?(round_trip(:run, Fixtures.run()).scope, :unscored_core)
  end

  test "a scope's widening round trips; a run without one has none" do
    for core <- [true, false] do
      scope = %{
        kind: :changed,
        ref: "main",
        files: [],
        core: false,
        widened: %{by: ["config/a.exs", "mix.exs"], core: core}
      }

      assert round_trip(:run, %{Fixtures.run() | scope: scope}).scope == scope

      encoded = Codec.encode(%{Fixtures.run() | scope: scope})

      for key <- ["by", "core"] do
        {_value, broken} = pop_in(encoded, ["scope", "widened", key])
        assert {:error, _message} = Codec.decode(:run, broken), key
      end
    end

    refute Map.has_key?(round_trip(:run, Fixtures.run()).scope, :widened)
  end

  test "a scope's tests followed by name round trip; a run without any has none" do
    followed = [
      %{test: "test/a_test.exs", sources: ["lib/a.ex", "src/a.ex"]},
      %{test: "test/x_test.exs", sources: []}
    ]

    scope = %{kind: :changed, ref: "main", files: [], core: true, followed_by_name: followed}
    run = %{Fixtures.run() | scope: scope}

    assert Codec.encode(run)["scope"]["followed_by_name"] == [
             %{"test" => "test/a_test.exs", "sources" => ["lib/a.ex", "src/a.ex"]},
             %{"test" => "test/x_test.exs", "sources" => []}
           ]

    assert round_trip(:run, run).scope == scope
    both = Map.put(scope, :unmatched_core, ["X.*"])
    assert round_trip(:run, %{run | scope: both}).scope == both
    refute Map.has_key?(round_trip(:run, Fixtures.run()).scope, :followed_by_name)
    refute Map.has_key?(Codec.encode(Fixtures.run())["scope"], "followed_by_name")
  end

  # HOL-320: the index a run moved aside, only when it moved one.
  test "a scope's index moved aside round trips, only when present" do
    old = "/p/_build/juggernaut-old-20261207T080000Z/coverage/index.etf"
    scope = %{kind: :changed, ref: "main", files: [], core: false, index_moved_aside: old}
    run = %{Fixtures.run() | scope: scope}

    assert Codec.encode(run)["scope"]["index_moved_aside"] == old
    assert round_trip(:run, run).scope == run.scope
    refute Map.has_key?(Codec.encode(Fixtures.run())["scope"], "index_moved_aside")

    bad = put_in(Codec.encode(run), ["scope", "index_moved_aside"], 1)
    assert {:error, message} = Codec.decode(:run, bad)
    assert message =~ "index_moved_aside"
  end

  test "a run with no summary and no finish time round trips" do
    run = Fixtures.run(summary: nil, finished_at: nil, recycles: [])
    assert round_trip(:run, run) == %{run | mutants: [], results: %{}}
  end

  test "encoded keys are strings and enumerations are strings" do
    encoded = Codec.encode(hd(Fixtures.run().mutants))
    assert encoded["module"] == "Elixir.Demo.Grant"
    assert encoded["function"] == "check/2"
    assert encoded["location"] == %{"start" => [41, 5], "end" => [41, 10]}
    assert encoded["core"] == true
  end

  test "an unknown enumeration value fails the decode instead of creating an atom" do
    encoded = Codec.encode(Fixtures.run().results["Grant.check/2:relational:4be1c09"])

    assert {:error, message} = Codec.decode(:result, %{encoded | "status" => "vaporised"})
    assert message =~ "cannot decode result"
    assert message =~ "vaporised"
  end

  test "a missing required key or a non-object fails the decode" do
    assert {:error, message} = Codec.decode(:phase, %{"name" => "plan"})
    assert message =~ "cannot decode phase"
    assert {:error, _} = Codec.decode(:run, [1, 2])
  end

  describe "a field of the wrong type fails the decode instead of raising" do
    setup do
      run = Fixtures.run()
      %{run: Codec.encode(run), mutant: Codec.encode(hd(run.mutants))}
    end

    test "in a run", %{run: run} do
      for {key, value} <- [
            {"scope", "oops"},
            {"phases", "x"},
            {"phases", ["x"]},
            {"summary", 7},
            {"recycles", "x"},
            {"started_at", 5},
            {"started_at", nil},
            {"lane", 3}
          ] do
        assert {:error, "cannot decode run: " <> _} = Codec.decode(:run, Map.put(run, key, value)),
               "#{key} => #{inspect(value)}"
      end
    end

    test "in a mutant or a result", %{mutant: mutant} do
      for {key, value} <- [{"location", "41:5"}, {"function", 12}, {"module", [1]}] do
        assert {:error, "cannot decode mutant: " <> _} =
                 Codec.decode(:mutant, Map.put(mutant, key, value)),
               "#{key} => #{inspect(value)}"
      end

      result = Codec.encode(Fixtures.run().results["Grant.check/2:relational:4be1c09"])

      assert {:error, "cannot decode result: " <> _} =
               Codec.decode(:result, %{result | "tests" => 1})
    end

    test "a scalar of the wrong type names the field and the expected type", %{
      run: run,
      mutant: mutant
    } do
      result = Codec.encode(Fixtures.run().results["Grant.check/2:relational:4be1c09"])
      test_ref = Codec.encode(Fixtures.test_ref("a", 1, []))
      summary = run["summary"]

      cases = [
        {:result, result, "duration_ms", "slow", "duration_ms: expected count"},
        {:result, result, "reason", 3, "reason: expected string"},
        {:mutant, mutant, "id", 42, "id: expected string"},
        {:mutant, mutant, "path", "x", "path: expected counts"},
        {:mutant, mutant, "path", [1, -1], "path: expected counts"},
        {:mutant, mutant, "clause", 1.5, "clause: expected count"},
        {:mutant, mutant, "location", %{"start" => ["a", 1], "end" => [1, 2]},
         "location: expected positives"},
        {:run, run, "seed", "x", "seed: expected count"},
        {:run, run, "workers", 0, "workers: expected positive"},
        {:run, run, "argv", ["ok", 1], "argv: expected strings"},
        {:test_ref, test_ref, "line", 0, "line: expected positive"},
        {:phase, %{"name" => "plan", "started_ms" => -1, "duration_ms" => 1}, "started_ms", -1,
         "started_ms: expected count"},
        {:summary, summary, "exit_code", 7, "exit_code: expected exit_code"},
        {:summary, summary, "wall_ms", "1s", "wall_ms: expected count"},
        {:summary, summary, "counts", %{"killed" => "2"}, "counts: expected count_map"}
      ]

      assert {:error, "cannot decode result: duration_ms: expected count, got: \"slow\""} =
               Codec.decode(:result, %{result | "duration_ms" => "slow"})

      for {kind, map, key, value, expected} <- cases do
        assert {:error, message} = Codec.decode(kind, Map.put(map, key, value)),
               "#{kind} #{key} => #{inspect(value)}"

        assert message =~ "cannot decode #{kind}: #{expected}, got: "
      end
    end

    test "absent or null optional scalars still decode to their defaults", %{mutant: mutant} do
      assert {:ok, decoded} =
               Codec.decode(:mutant, %{mutant | "path" => nil, "variant" => nil, "diff" => nil})

      assert {decoded.path, decoded.variant, decoded.diff} == {[], nil, ""}
    end

    @tag :tmp
    test "and a run.json holding one is a usage error from Runs.load/2", %{run: run, tmp_dir: dir} do
      {:ok, :created} = Layout.ensure(dir)
      :ok = Runs.write(dir, Fixtures.run())
      path = Layout.run_file(dir, run["id"])
      File.write!(path, Jason.encode!(Map.put(run, "scope", "oops")))

      assert {:error, %Error{type: :usage, message: message}} =
               Runs.load(dir, run["id"])

      assert message =~ "cannot read run #{run["id"]}: cannot decode run"
    end
  end

  test "summary count keys from a newer writer are kept as strings" do
    summary = Fixtures.run().summary
    encoded = Codec.encode(summary) |> put_in(["counts", "vaporised"], 2)
    assert {:ok, decoded} = Codec.decode(:summary, encoded)
    assert decoded.counts["vaporised"] == 2
    assert decoded.counts[:killed] == 2
  end

  test "atom!/2 accepts nil and known values only" do
    assert Codec.atom!(nil, [:a]) == nil
    assert Codec.atom!("a", [:a]) == :a
    assert_raise ArgumentError, fn -> Codec.atom!("b", [:a]) end
  end
end
