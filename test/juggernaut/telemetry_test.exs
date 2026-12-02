defmodule Juggernaut.TelemetryTest do
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Telemetry

  setup do
    id = "test-#{System.unique_integer([:positive])}"
    :ok = Telemetry.attach_forwarder(id, self())
    on_exit(fn -> Telemetry.detach(id) end)
    %{run_id: id}
  end

  test "events/0 lists every documented event" do
    events = Telemetry.events()

    for suffix <- [:start, :stop, :exception] do
      assert [:juggernaut, :run, suffix] in events
      assert [:juggernaut, :phase, suffix] in events
    end

    assert [:juggernaut, :mutant, :stop] in events
    assert [:juggernaut, :worker, :up] in events
    assert [:juggernaut, :worker, :recycle] in events
    assert [:juggernaut, :worker, :down] in events
    assert [:juggernaut, :cache, :lookup] in events
    assert length(events) == 11
  end

  test "span_run/2 emits start and stop, stop carrying start and stop metadata", %{run_id: id} do
    meta = %{run_id: id, lane: :gate, scope: :changed}

    result =
      Telemetry.span_run(meta, fn ->
        {:done, %{verdict: :pass, exit_code: 0, counts: %{killed: 3}}}
      end)

    assert result == :done
    assert_receive {:juggernaut_telemetry, [:juggernaut, :run, :start], %{system_time: _}, start}
    assert Map.delete(start, :telemetry_span_context) == meta
    assert is_reference(start.telemetry_span_context)

    assert_receive {:juggernaut_telemetry, [:juggernaut, :run, :stop], %{duration: duration},
                    stop}

    assert is_integer(duration) and duration >= 0
    assert %{run_id: ^id, lane: :gate, scope: :changed, verdict: :pass, exit_code: 0} = stop
    assert stop.telemetry_span_context == start.telemetry_span_context
    assert stop.counts == %{killed: 3}
  end

  test "a raising run emits exception and re-raises", %{run_id: id} do
    assert_raise RuntimeError, "boom", fn ->
      Telemetry.span_run(%{run_id: id, lane: :gate, scope: :full}, fn -> raise "boom" end)
    end

    assert_receive {:juggernaut_telemetry, [:juggernaut, :run, :exception], %{duration: _}, meta}
    assert meta.run_id == id
    assert meta.kind == :error
  end

  test "span_run/2 needs run_id, lane and scope", %{run_id: id} do
    # Read back through the process dictionary so the type checker does not reject the call.
    meta = Process.get(:no_such_key, %{run_id: id})

    assert_raise FunctionClauseError, fn ->
      Telemetry.span_run(meta, fn -> {:ok, %{}} end)
    end
  end

  test "span_phase/3 emits a phase span and returns the result with its duration", %{run_id: id} do
    assert {:value, ms} = Telemetry.span_phase(id, :plan, fn -> :value end)
    assert is_integer(ms) and ms >= 0

    assert_receive {:juggernaut_telemetry, [:juggernaut, :phase, :start], _,
                    %{run_id: ^id, phase: :plan}}

    assert_receive {:juggernaut_telemetry, [:juggernaut, :phase, :stop], %{duration: _},
                    %{run_id: ^id, phase: :plan}}
  end

  test "span_phase/3 refuses an unknown phase", %{run_id: id} do
    assert_raise FunctionClauseError, fn ->
      Telemetry.span_phase(id, String.to_atom("lunch"), fn -> :ok end)
    end
  end

  test "mutant_stop/2 emits the outcome of one mutant", %{run_id: id} do
    :ok =
      Telemetry.mutant_stop(id, %{
        mutant_id: "A.f/1:integer:abc1234",
        operator: :integer,
        status: :killed,
        kill_kind: :assertion,
        selection: :tests,
        worker: 2,
        reused?: false,
        duration_ms: 31,
        tests: 2
      })

    assert_receive {:juggernaut_telemetry, [:juggernaut, :mutant, :stop], measurements, meta}
    assert measurements.tests == 2
    assert measurements.duration == System.convert_time_unit(31, :millisecond, :native)
    assert meta.run_id == id
    assert meta.mutant_id == "A.f/1:integer:abc1234"
    assert meta.status == :killed
    assert meta.reused? == false
    refute Map.has_key?(meta, :duration_ms)
  end

  test "worker/5 and cache_lookup/2 emit their events", %{run_id: id} do
    :ok = Telemetry.worker(:recycle, id, 3, "ETS tables drifted", 120)
    :ok = Telemetry.cache_lookup(id, %{hits: 5, misses: 2, recorded_ms: 900})

    assert_receive {:juggernaut_telemetry, [:juggernaut, :worker, :recycle], %{duration: d},
                    %{run_id: ^id, worker: 3, reason: "ETS tables drifted"}}

    assert d == System.convert_time_unit(120, :millisecond, :native)

    assert_receive {:juggernaut_telemetry, [:juggernaut, :cache, :lookup],
                    %{hits: 5, misses: 2, recorded_ms: 900}, %{run_id: ^id}}

    assert_raise FunctionClauseError, fn ->
      Telemetry.worker(String.to_atom("exploded"), id, 1, "x", 0)
    end
  end

  test "detach/1 stops forwarding", %{run_id: id} do
    :ok = Telemetry.detach(id)
    Telemetry.cache_lookup(id, %{hits: 0, misses: 0, recorded_ms: 0})
    # The forwarder sends every event in the VM, and async tests run engines meanwhile,
    # so only an event of this test's own run would show the handler still attached.
    refute_received {:juggernaut_telemetry, _, _, %{run_id: ^id}}
    assert Telemetry.detach(id) == {:error, :not_found}
  end
end
