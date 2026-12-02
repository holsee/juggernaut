defmodule Juggernaut.Peer.FormatterTest do
  use Juggernaut.UnitCase, async: true

  # Drives the worker-side harness (switch, recorder, snapshot) that a mutation worker
  # runs on: left out of Juggernaut's own mutation runs (test_helper.exs).
  @moduletag :harness

  alias Juggernaut.Peer.Formatter
  alias Juggernaut.Peer.Runner
  alias Juggernaut.Peer.TestOutput

  defp test_with(state, time \\ 12) do
    %ExUnit.Test{module: Demo.Test, name: :"test a", state: state, time: time, tags: %{}}
  end

  defp failed(kind, reason), do: {:failed, [{kind, reason, []}]}

  describe "outcome/1" do
    test "a passing test" do
      assert Formatter.outcome(test_with(nil)) ==
               %{id: {Demo.Test, :"test a"}, state: :passed, time_us: 12, failure: nil}
    end

    test "failures keep their kind, exception and banner" do
      assertion = %ExUnit.AssertionError{message: "Assertion with == failed"}

      assert %{state: :failed, failure: failure} =
               Formatter.outcome(test_with(failed(:error, assertion)))

      assert failure.kind == :error
      assert failure.exception == ExUnit.AssertionError
      assert failure.message =~ "Assertion with == failed"

      assert %{failure: %{kind: :throw, exception: nil, message: message}} =
               Formatter.outcome(test_with(failed(:throw, :boom)))

      assert message =~ "throw"

      linked = failed({:EXIT, self()}, :killed)
      assert %{failure: %{kind: :EXIT, exception: nil}} = Formatter.outcome(test_with(linked))
    end

    test "a long failure message is cut" do
      error = %RuntimeError{message: String.duplicate("x", 5_000)}

      assert %{failure: %{message: message}} = Formatter.outcome(test_with(failed(:error, error)))
      assert String.length(message) == 2_000
    end

    test "excluded, skipped and invalid tests keep their state, with no failure" do
      for state <- [:excluded, :skipped, :invalid] do
        assert %{state: ^state, failure: nil} = Formatter.outcome(test_with({state, "why"}))
      end
    end
  end

  describe "the formatter process" do
    test "sends each started and finished test, the max-failures stop and the end, tagged" do
      job = make_ref()
      {:ok, state} = Formatter.init(juggernaut_collector: self(), juggernaut_job: job)

      assert {:noreply, ^state} = Formatter.handle_cast({:test_started, test_with(nil)}, state)
      assert_received {:juggernaut_started, ^job, {Demo.Test, :"test a"}}

      assert {:noreply, ^state} = Formatter.handle_cast({:test_finished, test_with(nil)}, state)
      assert_received {:juggernaut_test, ^job, %{state: :passed}}

      assert {:noreply, ^state} = Formatter.handle_cast(:max_failures_reached, state)
      assert_received {:juggernaut_max_failures, ^job}

      assert {:noreply, ^state} = Formatter.handle_cast({:module_started, :ignored}, state)
      assert {:noreply, ^state} = Formatter.handle_cast({:suite_finished, %{run: 1}}, state)
      assert_received {:juggernaut_suite_finished, ^job}
      refute_received _other
    end

    test "keeps the tests and modules started and not finished in the job's table" do
      table = :ets.new(:running, [:public, :set])
      {:ok, state} = Formatter.init(juggernaut_running: table)
      module = %ExUnit.TestModule{name: Demo.Test}

      Formatter.handle_cast({:module_started, module}, state)
      Formatter.handle_cast({:test_started, test_with(nil)}, state)

      assert Runner.running(table) == %{
               running: [{Demo.Test, :"test a"}],
               running_modules: [Demo.Test]
             }

      Formatter.handle_cast({:test_finished, test_with(nil)}, state)
      assert Runner.running(table) == %{running: [], running_modules: [Demo.Test]}
      Formatter.handle_cast({:module_finished, module}, state)
      assert Runner.running(table) == %{running: [], running_modules: []}
    end

    test "a failed test's own output goes with its failure; a passed test's is dropped" do
      {:ok, original} = StringIO.open("")
      {:ok, device} = TestOutput.start(original)
      {:ok, state} = Formatter.init(juggernaut_collector: self(), juggernaut_output: device)

      write = fn text ->
        send(device, {:io_request, self(), make_ref(), {:put_chars, :unicode, text}})
      end

      :proc_lib.set_label({Demo.Test, :"test a"})
      write.("fatal: not a git repository
")
      assert_receive {:io_reply, _ref, :ok}

      failed = test_with(failed(:error, %RuntimeError{message: "boom"}))
      Formatter.handle_cast({:test_finished, failed}, state)
      assert_received {:juggernaut_test, _job, %{failure: %{output: output}}}
      assert output == "fatal: not a git repository
"

      write.("chatter
")
      assert_receive {:io_reply, _ref, :ok}
      Formatter.handle_cast({:test_finished, test_with(nil)}, state)
      assert_received {:juggernaut_test, _job, %{failure: nil}}
      assert TestOutput.take(device, {Demo.Test, :"test a"}) == nil
      TestOutput.stop(device)
    end

    test "a table that is gone reads as nothing running" do
      table = :ets.new(:running, [:public, :set])
      :ets.delete(table)
      assert Runner.running(table) == %{running: [], running_modules: []}
    end

    test "with no collector it sends nothing" do
      {:ok, state} = Formatter.init([])
      assert {:noreply, ^state} = Formatter.handle_cast({:test_finished, test_with(nil)}, state)
      refute_received _any
    end
  end
end
