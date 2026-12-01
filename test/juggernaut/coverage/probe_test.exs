defmodule Juggernaut.Coverage.ProbeTest do
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Coverage.Probe

  @files %{
    "test/a_test.exs" => [{A, :"test 1"}, {A, :"test 2"}],
    "test/b_test.exs" => [{B, :"test 3"}],
    "test/c_test.exs" => [{C, :"test 4"}]
  }

  describe "plan/3" do
    test "packs files longest first, each to the least loaded worker" do
      durations = %{
        {A, :"test 1"} => 50,
        {A, :"test 2"} => 50,
        {B, :"test 3"} => 70,
        {C, :"test 4"} => 30
      }

      assert Probe.plan(@files, durations, 2) ==
               [["test/a_test.exs"], ["test/b_test.exs", "test/c_test.exs"]]
    end

    test "with no durations, files are dealt by name; extra workers get none" do
      assert Probe.plan(@files, %{}, 4) ==
               [["test/a_test.exs"], ["test/b_test.exs"], ["test/c_test.exs"], []]
    end
  end

  describe "file_result/2" do
    test "a passing job's own hits become the file's" do
      result = %{
        status: :ok,
        counts: %{failed: 0, run: 2},
        outcomes: [],
        hits: [{3, :job}, {4, {:test, {A, :"test 1"}}}],
        us: 900,
        drift: []
      }

      assert Probe.file_result("test/a_test.exs", result) ==
               {:ok,
                %{
                  hits: [{3, {:file, "test/a_test.exs"}}, {4, {:test, {A, :"test 1"}}}],
                  us: 900,
                  tests: 2,
                  drift: []
                }}
    end

    test "a failing test, a harness error, a deadline or a dead worker fails the probe" do
      failed = %{
        status: :ok,
        counts: %{failed: 1, run: 2},
        outcomes: [%{id: {A, :"test 1"}, state: :failed}, %{id: {A, :"test 2"}, state: :passed}]
      }

      assert {:error, {message, details}} = Probe.file_result("f", failed)
      assert message == "tests fail during the probe: [{A, :\"test 1\"}]"
      assert details.reason == "tests_failed"
      assert details.tests == [~s({A, :"test 1"})]
      assert details.failures == []
      assert details.hint =~ "sandbox"
      assert details.hint =~ "without .git"

      # With the failure recorded, the error says why, on one line, and the details keep
      # the message as ExUnit wrote it.
      why = %{kind: :error, exception: ExUnit.AssertionError, message: "Assertion\n  failed"}
      [first | rest] = failed.outcomes
      outcomes = [Map.put(first, :failure, why) | rest]

      assert {:error, {message, details}} = Probe.file_result("f", %{failed | outcomes: outcomes})

      assert message ==
               "tests fail during the probe: [{A, :\"test 1\"}]; " <>
                 "first failure, {A, :\"test 1\"}: Assertion failed"

      assert details.failures == [%{test: ~s({A, :"test 1"}), message: "Assertion\n  failed"}]

      # An invalid test (its setup_all failed) counts as failing; at most 10 are named.
      ids = for n <- 1..11, do: {A, :"test #{n}"}
      outcomes = Enum.map(ids, &%{id: &1, state: :invalid})

      assert {:error, {message, details}} = Probe.file_result("f", %{failed | outcomes: outcomes})
      assert message == "tests fail during the probe: #{inspect(ids, limit: 10)}"
      assert length(details.tests) == 11

      assert inspect(ids, limit: 10) =~ ", ...]"

      assert Probe.file_result("f", %{status: :harness_error, message: "boom"}) ==
               {:error, {"boom", %{reason: "harness_error"}}}

      assert Probe.file_result("f", %{status: :timeout}) ==
               {:error, {"the probe job passed its deadline", %{reason: "timeout"}}}

      assert Probe.file_result("f", %{status: :down, reason: ":killed"}) ==
               {:error,
                {"the worker died during the probe job: :killed", %{reason: "worker_down"}}}
    end

    test "a deadline that passed names the tests still running, else their module" do
      hung = %{status: :timeout, running: [{B, :"test 3"}], running_modules: [B]}

      assert {:error, {message, %{reason: "timeout", running: [~s({B, :"test 3"})]}}} =
               Probe.file_result("f", hung)

      assert message == ~s(the probe job passed its deadline while running [{B, :"test 3"}])

      in_setup = %{status: :timeout, running: [], running_modules: [B]}

      assert {:error, {message, %{reason: "timeout", running: ["B"]}}} =
               Probe.file_result("f", in_setup)

      assert message ==
               "the probe job passed its deadline in [B], outside its tests " <>
                 "(in setup_all or on_exit)"

      # A peer that did not answer which tests it ran: the deadline alone.
      assert Probe.file_result("f", %{status: :timeout, running: [], running_modules: []}) ==
               {:error, {"the probe job passed its deadline", %{reason: "timeout"}}}
    end

    test "failing tests stop the probe with their failures in the error's details" do
      why = %{
        kind: :error,
        exception: ExUnit.AssertionError,
        message: "fatal: not a git repository"
      }

      job = %{
        status: :ok,
        counts: %{failed: 1, run: 1},
        outcomes: [%{id: {B, :"test 3"}, state: :failed, failure: why}]
      }

      worker = fake_worker([{:ok, job}])

      assert {:error,
              %Juggernaut.Error{
                type: :infrastructure,
                category: "probe",
                retry: false,
                message: message,
                details: details
              }} =
               Probe.run([{1, worker}], Map.take(@files, ["test/b_test.exs"]))

      assert message =~ "the coverage probe failed on test/b_test.exs (worker 1): tests fail"
      assert message =~ "fatal: not a git repository"

      assert %{phase: "probe", file: "test/b_test.exs", worker: 1, reason: "tests_failed"} =
               details

      assert details.tests == [~s({B, :"test 3"})]

      assert [%{test: ~s({B, :"test 3"}), message: "fatal: not a git repository"}] =
               details.failures
    end
  end

  test "a worker error stops the probe with an infrastructure error naming the file" do
    worker =
      spawn_link(fn ->
        receive do
          {:"$gen_call", from, {:run, _job, _deadline}} ->
            GenServer.reply(
              from,
              {:error, Juggernaut.Error.infrastructure("worker 1 failed to boot")}
            )
        end
      end)

    # A worker that failed may not next time: a retry can help.
    assert {:error,
            %Juggernaut.Error{
              type: :infrastructure,
              category: "probe",
              retry: true,
              message: message,
              details: details
            }} = Probe.run([{1, worker}], Map.take(@files, ["test/b_test.exs"]))

    assert message ==
             "the coverage probe failed on test/b_test.exs (worker 1): worker 1 failed to boot"

    assert details.phase == "probe"
    assert details.reason == "worker_error"
  end

  test "a probe job past its deadline fails the probe, and a retry can help" do
    worker = fake_worker([{:ok, %{status: :timeout}}])

    assert {:error, %Juggernaut.Error{category: "probe", retry: true, details: details}} =
             Probe.run([{1, worker}], Map.take(@files, ["test/b_test.exs"]))

    assert details.reason == "timeout"
  end

  # A fake worker: answers each request with the next reply and tells the test what it
  # was asked.
  defp fake_worker(replies) do
    test = self()

    spawn_link(fn ->
      Enum.each(replies, fn reply ->
        receive do
          {:"$gen_call", from, request} ->
            send(test, {:asked, request})
            GenServer.reply(from, reply)
        end
      end)
    end)
  end

  defp job(hits, residue, drift \\ []) do
    %{
      status: :ok,
      counts: %{failed: 0, run: 1},
      outcomes: [],
      hits: hits,
      residue: residue,
      us: 10,
      drift: drift
    }
  end

  describe "a job that entered holding earlier jobs' state" do
    test "is probed again on a recycled worker, and the fresh job's hits stand" do
      worker =
        fake_worker([
          {:ok, job([], ["the state of MemoApp.Cache differs from boot"])},
          :ok,
          {:ok, job([{5, {:test, {B, :"test 3"}}}], [])}
        ])

      assert {:ok, %{"test/b_test.exs" => result}} =
               Probe.run([{1, worker}], Map.take(@files, ["test/b_test.exs"]))

      assert result.hits == [{5, {:test, {B, :"test 3"}}}]
      assert_received {:asked, {:run, _job, _deadline}}

      assert_received {:asked, {:recycle, reason}}
      assert reason =~ "holding earlier jobs' state: the state of MemoApp.Cache differs"

      assert_received {:asked, {:run, _job, _deadline}}
    end

    test "is probed again without a second recycle when its drift recycled the worker" do
      worker =
        fake_worker([
          {:ok, job([], ["ETS table :memo (protected) differs from boot"], ["a name"])},
          {:ok, job([{5, :job}], [])}
        ])

      assert {:ok, %{"test/b_test.exs" => result}} =
               Probe.run([{1, worker}], Map.take(@files, ["test/b_test.exs"]))

      assert result.hits == [{5, {:file, "test/b_test.exs"}}]
      assert_received {:asked, {:run, _job, _deadline}}
      assert_received {:asked, {:run, _job, _deadline}}
      refute_received {:asked, {:recycle, _reason}}
    end

    test "a recycle that fails stops the probe" do
      error = Juggernaut.Error.infrastructure("worker 1 failed to boot")

      worker =
        fake_worker([{:ok, job([], ["the state of S differs from boot"])}, {:error, error}])

      assert {:error, %Juggernaut.Error{message: message}} =
               Probe.run([{1, worker}], Map.take(@files, ["test/b_test.exs"]))

      assert message =~ "failed on test/b_test.exs (worker 1): worker 1 failed to boot"
    end
  end

  describe "a job that leaves state a restore cannot put back" do
    defp leaving(left, drift \\ []), do: Map.put(job([], [], drift), :left, left)

    test "asks the worker for what it leaves" do
      worker = fake_worker([{:ok, job([], [])}])
      assert {:ok, _results} = Probe.run([{1, worker}], Map.take(@files, ["test/b_test.exs"]))
      assert_received {:asked, {:run, %{left: true}, _deadline}}
    end

    test "recycles its worker before the worker's next file, which then runs once" do
      files = Map.take(@files, ["test/a_test.exs", "test/b_test.exs"])

      worker =
        fake_worker([
          {:ok, leaving(["the state of S differs from boot"])},
          :ok,
          {:ok, job([{5, :job}], [])}
        ])

      assert {:ok, %{"test/a_test.exs" => _a, "test/b_test.exs" => b}} =
               Probe.run([{1, worker}], files)

      assert b.hits == [{5, {:file, "test/b_test.exs"}}]
      assert_received {:asked, {:run, %{only_test_ids: first}, _deadline}}
      assert MapSet.member?(first, {A, :"test 1"})
      assert_received {:asked, {:recycle, reason}}

      assert reason ==
               "a probe job left state a restore cannot put back: the state of S differs from boot"

      assert_received {:asked, {:run, %{only_test_ids: second}, _deadline}}
      assert MapSet.to_list(second) == [{B, :"test 3"}]
      refute_received {:asked, _more}
    end

    test "on the worker's last file, or when its drift recycled the worker, recycles nothing" do
      worker = fake_worker([{:ok, leaving(["the state of S differs from boot"])}])
      assert {:ok, _results} = Probe.run([{1, worker}], Map.take(@files, ["test/b_test.exs"]))
      assert_received {:asked, {:run, _job, _deadline}}
      refute_received {:asked, {:recycle, _reason}}

      files = Map.take(@files, ["test/a_test.exs", "test/b_test.exs"])

      worker =
        fake_worker([
          {:ok, leaving(["the state of S differs from boot"], ["a name"])},
          {:ok, job([], [])}
        ])

      assert {:ok, _results} = Probe.run([{1, worker}], files)
      assert_received {:asked, {:run, _first, _deadline}}
      assert_received {:asked, {:run, _second, _deadline}}
      refute_received {:asked, {:recycle, _reason}}
    end

    test "a recycle that fails stops the probe" do
      error = Juggernaut.Error.infrastructure("worker 1 failed to boot")
      files = Map.take(@files, ["test/a_test.exs", "test/b_test.exs"])

      worker =
        fake_worker([{:ok, leaving(["the state of S differs from boot"])}, {:error, error}])

      assert {:error, %Juggernaut.Error{message: message}} = Probe.run([{1, worker}], files)
      assert message =~ "failed on test/a_test.exs (worker 1): worker 1 failed to boot"
    end
  end
end
