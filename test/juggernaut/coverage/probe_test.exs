defmodule Juggernaut.Coverage.ProbeTest do
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Coverage.Probe

  @files %{
    "test/a_test.exs" => [{A, :"test 1"}, {A, :"test 2"}],
    "test/b_test.exs" => [{B, :"test 3"}],
    "test/c_test.exs" => [{C, :"test 4"}]
  }

  describe "order/2" do
    test "longest first by the time each file's last probe took" do
      costs = %{"test/a_test.exs" => 100, "test/b_test.exs" => 70, "test/c_test.exs" => 300}
      assert Probe.order(@files, costs) == ~w(test/c_test.exs test/a_test.exs test/b_test.exs)
    end

    test "a file never probed first, then by name on a tie" do
      costs = %{"test/a_test.exs" => 100, "test/b_test.exs" => 100}
      assert Probe.order(@files, costs) == ~w(test/c_test.exs test/a_test.exs test/b_test.exs)
      assert Probe.order(@files, %{}) == ~w(test/a_test.exs test/b_test.exs test/c_test.exs)

      # A map of more than 32 keys does not list them sorted.
      many = Map.new(1..40, &{"test/t#{&1}_test.exs", []})
      assert Probe.order(many, %{}) == Enum.sort(Map.keys(many))
    end
  end

  describe "the workers share one queue" do
    # The fakes answer by file, never by worker: which worker's task takes the queue's
    # first file is not fixed, so no test names a worker.
    @ok {:ok,
         %{
           status: :ok,
           counts: %{failed: 0, run: 1},
           outcomes: [],
           hits: [],
           residue: [],
           us: 10,
           drift: []
         }}

    test "a worker that is free takes the next file, whichever worker it is" do
      replies = %{
        "test/c_test.exs" => {:wait, @ok},
        "test/b_test.exs" => @ok,
        "test/a_test.exs" => @ok
      }

      workers = [{1, queue_worker(replies)}, {2, queue_worker(replies)}]
      # Longest first: c, then b, then a, whatever their names say.
      costs = %{"test/a_test.exs" => 100, "test/b_test.exs" => 200, "test/c_test.exs" => 300}

      probe = Task.async(fn -> Probe.run(workers, @files, costs: costs) end)
      assert_receive {:took, slow, "test/c_test.exs", _task}
      assert_receive {:took, fast, "test/b_test.exs", _task}
      assert_receive {:took, ^fast, "test/a_test.exs", _task}
      send(slow, :go)

      assert {:ok, results} = Task.await(probe)
      index = Map.new(workers, fn {i, pid} -> {pid, i} end)
      assert results["test/c_test.exs"].worker == index[slow]
      assert results["test/b_test.exs"].worker == index[fast]
      assert results["test/a_test.exs"].worker == index[fast]
      refute slow == fast
    end

    test "after an error, a worker that finishes its file takes no other" do
      replies = %{
        "test/a_test.exs" => {:wait, @ok},
        "test/b_test.exs" => {:ok, %{status: :harness_error, message: "b broke"}},
        "test/c_test.exs" => @ok
      }

      workers = [{1, queue_worker(replies)}, {2, queue_worker(replies)}]
      costs = %{"test/a_test.exs" => 300, "test/b_test.exs" => 200, "test/c_test.exs" => 100}

      probe = Task.async(fn -> Probe.run(workers, @files, costs: costs) end)
      assert_receive {:took, holder, "test/a_test.exs", _task}
      assert_receive {:took, _other, "test/b_test.exs", failing}
      # The failing worker's task has stopped the queue once it is gone.
      await_down(failing)
      send(holder, :go)

      assert {:error, %Juggernaut.Error{details: %{file: "test/b_test.exs"}}} =
               Task.await(probe)

      refute_received {:took, _worker, "test/c_test.exs", _task}
    end

    test "an error stops the queue; the failed file first in order is named, not the first to fail" do
      failing = fn message -> {:ok, %{status: :harness_error, message: message}} end

      replies = %{
        "test/b_test.exs" => {:wait, failing.("b broke")},
        "test/a_test.exs" => failing.("a broke"),
        "test/c_test.exs" => @ok
      }

      workers = [{1, queue_worker(replies)}, {2, queue_worker(replies)}]
      costs = %{"test/a_test.exs" => 200, "test/b_test.exs" => 300, "test/c_test.exs" => 100}

      probe = Task.async(fn -> Probe.run(workers, @files, costs: costs) end)
      assert_receive {:took, holder, "test/b_test.exs", _task}
      assert_receive {:took, _other, "test/a_test.exs", first_to_fail}
      await_down(first_to_fail)
      send(holder, :go)

      assert {:error, %Juggernaut.Error{details: %{file: "test/b_test.exs"}}} =
               Task.await(probe)

      # The file left in the queue was never run.
      refute_received {:took, _worker, "test/c_test.exs", _task}
    end

    test "of the failed files, the one first in the queue's order is named" do
      assert Probe.outcome([{:ok, %{"x" => 1}}, {:error, 3, :e3}, {:error, 2, :e2}]) ==
               {:error, :e2}

      assert Probe.outcome([{:ok, %{"x" => 1}}, {:ok, %{"y" => 2}}]) ==
               {:ok, %{"x" => 1, "y" => 2}}
    end

    test "a job that leaves state recycles nothing when the queue is empty" do
      leaves = {:ok, Map.put(elem(@ok, 1), :left, ["the state of S differs from boot"])}

      replies = %{
        "test/a_test.exs" => {:wait, leaves},
        "test/b_test.exs" => @ok,
        "test/c_test.exs" => @ok
      }

      workers = [{1, queue_worker(replies)}, {2, queue_worker(replies)}]
      costs = %{"test/a_test.exs" => 300, "test/b_test.exs" => 200, "test/c_test.exs" => 100}

      probe = Task.async(fn -> Probe.run(workers, @files, costs: costs) end)
      assert_receive {:took, holder, "test/a_test.exs", _task}
      assert_receive {:took, other, "test/b_test.exs", _task}
      assert_receive {:took, ^other, "test/c_test.exs", _task}
      send(holder, :go)

      assert {:ok, _results} = Task.await(probe)
      refute_received {:recycled, _worker}
    end
  end

  # A fake worker for the queue tests: answers each job by its file from `replies` (a
  # reply, or `{:wait, reply}`, given once the test sends this fake `:go`), and every
  # recycle with :ok. It tells the test `{:took, self(), file, task}`, `task` being the
  # process that runs the worker's queue, and `{:recycled, self()}`.
  defp queue_worker(replies) do
    test = self()
    spawn_link(fn -> serve(test, replies) end)
  end

  defp serve(test, replies) do
    receive do
      {:"$gen_call", {task, _tag} = from, {:run, job, _deadline}} ->
        file = job_file(job)
        send(test, {:took, self(), file, task})
        GenServer.reply(from, ready(Map.fetch!(replies, file)))

      {:"$gen_call", from, {:recycle, _reason}} ->
        send(test, {:recycled, self()})
        GenServer.reply(from, :ok)
    end

    serve(test, replies)
  end

  defp job_file(%{only_test_ids: ids}) do
    [{module, _name} | _] = Enum.to_list(ids)
    Map.fetch!(%{A => "test/a_test.exs", B => "test/b_test.exs", C => "test/c_test.exs"}, module)
  end

  defp await_down(pid) do
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, _reason}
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
  # was asked, both as `{:asked, request}` and as `{:asked, worker, request}`. A reply
  # `{:wait, reply}` is given once the test sends the worker `:go`.
  defp fake_worker(replies) do
    test = self()

    spawn_link(fn ->
      Enum.each(replies, fn reply ->
        receive do
          {:"$gen_call", from, request} ->
            send(test, {:asked, request})
            send(test, {:asked, self(), request})
            GenServer.reply(from, ready(reply))
        end
      end)
    end)
  end

  defp ready({:wait, reply}) do
    receive do
      :go -> reply
    end
  end

  defp ready(reply), do: reply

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
