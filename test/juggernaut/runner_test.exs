defmodule Juggernaut.RunnerTest do
  @moduledoc """
  The dispatch logic against scripted workers: each job request is sent to the test
  process and answered by a function of the request, so ordering, strikes, control,
  retries and the dispatch limits are checked without peers.
  """
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Config
  alias Juggernaut.Error
  alias Juggernaut.Mutant
  alias Juggernaut.Result
  alias Juggernaut.Runner
  alias Juggernaut.Sandbox.Watch

  @a {T, :"test a"}
  @b {T, :"test b"}
  @k {T, :"test k"}
  @inventory %{
    @a => %{file: "test/t_test.exs", line: 3},
    @b => %{file: "test/t_test.exs", line: 7},
    @k => %{file: "test/k_test.exs", line: 11}
  }

  defp mutant(id, switch, core?),
    do: %Mutant{id: id, key: "key-" <> id, switch: switch, file: "lib/x.ex", core?: core?}

  defp job(id, switch, opts \\ []) do
    Map.merge(
      %{
        mutant: mutant(id, switch, Keyword.get(opts, :core?, false)),
        selection: :tests,
        reason: nil,
        tests: [@a, @b],
        strike: nil,
        cost_ms: 1,
        timeout_ms: 1_000,
        deadline_ms: 2_000
      },
      Map.new(Keyword.delete(opts, :core?))
    )
  end

  defp outcome(id, :passed), do: %{id: id, state: :passed, time_us: 2_000, failure: nil}

  defp outcome(id, :failed),
    do: %{
      id: id,
      state: :failed,
      time_us: 3_000,
      failure: %{kind: :error, exception: ExUnit.AssertionError, message: "failed"}
    }

  defp ran(outcomes) do
    failed = Enum.count(outcomes, &(&1.state == :failed))
    %{status: :ok, outcomes: outcomes, counts: %{failed: failed}, drift: []}
  end

  # Passes every test, except `killer` (when given) while a mutant is on.
  defp answer(request, killer) do
    ids = Enum.sort(request.only_test_ids)

    ran(
      for id <- ids do
        if request.switch != 0 and id == killer,
          do: outcome(id, :failed),
          else: outcome(id, :passed)
      end
    )
  end

  # Worker calls that report each request to the test process and answer with `fun`.
  defp scripted(fun) do
    test = self()

    [
      run_job: fn pid, request, deadline ->
        send(test, {:request, pid, request.switch, Enum.sort(request.only_test_ids), deadline})

        case fun.(request) do
          {:error, _error} = error -> error
          result -> {:ok, result}
        end
      end,
      recycle: fn pid, reason ->
        send(test, {:recycle, pid, reason})
        :ok
      end,
      inventory: @inventory
    ]
  end

  defp requests do
    receive do
      {:request, pid, switch, tests, _deadline} -> [{pid, switch, tests} | requests()]
    after
      0 -> []
    end
  end

  defp recycles do
    receive do
      {:recycle, pid, reason} -> [{pid, reason} | recycles()]
    after
      0 -> []
    end
  end

  # A counter-backed answer: the n-th request (from 1) gets `fun.(request, n)`.
  defp counted(fun) do
    counter = :counters.new(1, [])

    fn request ->
      :counters.add(counter, 1, 1)
      fun.(request, :counters.get(counter, 1))
    end
  end

  test "jobs go out in queue order, one per idle worker" do
    jobs = [job("c", 3), job("a", 1), job("b", 2)]
    %{results: results, stopped: nil} = Runner.run(jobs, [{1, :w1}], scripted(&answer(&1, nil)))

    assert Enum.map(requests(), &elem(&1, 1)) == [3, 1, 2]
    assert Enum.map(~w(a b c), &results[&1].status) == [:survived, :survived, :survived]
  end

  test "every worker takes jobs until the queue is empty" do
    jobs = for i <- 1..6, do: job("m#{i}", i)
    %{results: results} = Runner.run(jobs, [{1, :w1}, {2, :w2}], scripted(&answer(&1, nil)))

    assert map_size(results) == 6
    assert requests() |> Enum.map(&elem(&1, 0)) |> Enum.uniq() |> Enum.sort() == [:w1, :w2]
  end

  test "a survivor's result lists the tests that ran, with file:line, and its selection reason" do
    %{results: %{"m" => result}} =
      Runner.run([job("m", 1, reason: "why")], [{1, :w1}], scripted(&answer(&1, nil)))

    assert %Result{status: :survived, worker: 1, reason: "why", control: nil} = result

    assert Enum.map(result.tests, &{&1.id, &1.outcome, &1.duration_ms}) ==
             [{"test/t_test.exs:3", :passed, 2}, {"test/t_test.exs:7", :passed, 2}]
  end

  test "the previous killer strikes alone first, and a kill there ends the job" do
    job = job("m", 5, tests: [@k, @a, @b], strike: [@k])
    opts = [control?: false] ++ scripted(&answer(&1, @k))
    %{results: %{"m" => result}} = Runner.run([job], [{1, :w1}], opts)

    assert requests() == [{:w1, 5, [@k]}]
    assert result.status == :killed and result.kill_kind == :assertion
    assert result.killed_by.id == "test/k_test.exs:11" and result.control == :skipped
  end

  test "every run of a job, its control's included, names the modules in the job's order" do
    job = job("m", 5, tests: [{X, :"test x"}, @a, @b, {A, :"test y"}], strike: [{X, :"test x"}])
    test = self()

    opts =
      [control?: true] ++
        Keyword.update!(scripted(&answer(&1, @a)), :run_job, fn run_job ->
          fn pid, request, deadline ->
            send(test, {:order, request.order})
            run_job.(pid, request, deadline)
          end
        end)

    %{results: %{"m" => result}} = Runner.run([job], [{1, :w1}], opts)
    assert result.status == :killed and result.control == :passed

    # The strike, the rest, then the control's two runs: one order, the job's.
    {:messages, messages} = Process.info(self(), :messages)
    assert for({:order, order} <- messages, do: order) == List.duplicate([X, T, A], 4)
    assert Runner.module_order(job.tests) == [X, T, A]
  end

  test "a strike that does not kill is followed by the rest of the tests" do
    job = job("m", 5, tests: [@k, @a, @b], strike: [@k])
    %{results: %{"m" => result}} = Runner.run([job], [{1, :w1}], scripted(&answer(&1, @b)))

    assert requests() == [{:w1, 5, [@k]}, {:w1, 5, [@a, @b]}]
    assert result.status == :killed and result.killed_by.id == "test/t_test.exs:7"
    assert result.control == :skipped

    assert Enum.map(result.tests, & &1.id) ==
             ["test/k_test.exs:11", "test/t_test.exs:3", "test/t_test.exs:7"]
  end

  test "a controlled kill reruns the tests its job ran, in the same order, with every mutant off" do
    opts = [control?: true] ++ scripted(&answer(&1, @a))
    %{results: %{"m" => result}} = Runner.run([job("m", 4)], [{1, :w1}], opts)

    assert requests() == [{:w1, 4, [@a, @b]}, {:w1, 0, [@a, @b]}]
    assert result.status == :killed and result.control == :passed
    assert recycles() == []
  end

  test "a failing control runs first on a fresh worker, then the mutant on another" do
    # Request 2 (the first control) fails, as it would on a worker the mutant left a
    # wrong value on; afterwards the test passes with the mutant off.
    fun =
      counted(fn request, n ->
        if n == 2, do: ran([outcome(@a, :failed)]), else: answer(request, @a)
      end)

    %{results: %{"m" => result}} =
      Runner.run([job("m", 4)], [{1, :w1}], [control?: true] ++ scripted(fun))

    # The fresh worker's first job is the control, before the mutant can write anything.
    assert [{:w1, 4, _}, {:w1, 0, [@a, @b]}, {:w1, 0, [@a, @b]}, {:w1, 4, _}] = requests()

    assert [{:w1, "the control failed: " <> _}, {:w1, "the control passed on a fresh" <> _}] =
             recycles()

    assert result.status == :killed and result.control == :recovered
  end

  test "a mutant that leaves state failing its control on the warm worker is still killed" do
    # The warm worker's control sees what the mutant wrote (it fails whenever a mutant ran
    # last on the VM); every run on a fresh VM sees a clean one.
    {:ok, vm} = Agent.start_link(fn -> :clean end)

    run_job = fn _pid, request, _deadline ->
      dirty? =
        Agent.get_and_update(vm, &{&1 == :dirty, if(request.switch != 0, do: :dirty, else: &1)})

      killer = if request.switch != 0 or dirty?, do: @a

      {:ok,
       ran(
         for id <- Enum.sort(request.only_test_ids),
             do: outcome(id, if(id == killer, do: :failed, else: :passed))
       )}
    end

    recycle = fn _pid, _reason -> Agent.update(vm, fn _ -> :clean end) end

    %{results: %{"m" => result}} =
      Runner.run([job("m", 4)], [{1, :w1}],
        control?: true,
        run_job: run_job,
        recycle: recycle,
        inventory: @inventory
      )

    assert result.status == :killed and result.kill_kind == :assertion
    assert result.control == :recovered
  end

  test "a fresh worker that lets the mutant survive gives a survivor" do
    fun =
      counted(fn request, n ->
        cond do
          n == 2 -> ran([outcome(@a, :failed)])
          n >= 4 -> answer(request, nil)
          true -> answer(request, @a)
        end
      end)

    %{results: %{"m" => result}} =
      Runner.run([job("m", 4)], [{1, :w1}], [control?: true] ++ scripted(fun))

    assert result.status == :survived and result.control == :recovered
  end

  test "a survivor on a worker holding earlier jobs' state runs again on a fresh worker" do
    # The first run finds a memo an earlier job filled and survives; the fresh worker's
    # run computes and kills.
    fun =
      counted(fn request, n ->
        if n == 1,
          do: Map.put(answer(request, nil), :residue, ["the state of Memo changed since boot"]),
          else: answer(request, @a)
      end)

    %{results: %{"m" => result}} =
      Runner.run([job("m", 4)], [{1, :w1}], [control?: true] ++ scripted(fun))

    assert [{:w1, "a survivor on a worker holding earlier jobs' state: the state of Memo" <> _}] =
             recycles()

    assert [{:w1, 4, _}, {:w1, 4, _}, {:w1, 0, [@a, @b]}] = requests()
    assert result.status == :killed and result.control == :passed
  end

  test "a survivor on a clean worker, or on a reconfirmation's fresh one, is not run again" do
    dirty = fn request -> Map.put(answer(request, nil), :residue, ["left state"]) end

    %{results: %{"m" => clean}} =
      Runner.run([job("m", 4)], [{1, :w1}], [control?: true] ++ scripted(&answer(&1, nil)))

    assert clean.status == :survived and recycles() == []
    assert [_one] = requests()

    %{results: %{"f" => fresh}} =
      Runner.run([job("f", 4, fresh?: true)], [{1, :w1}], [control?: true] ++ scripted(dirty))

    assert fresh.status == :survived
    assert [{:w1, "a fresh worker to reconfirm"}] = recycles()
    assert [_one] = requests()
  end

  # HOL-272: a fresh worker's first run pays for its dependencies' modules loading and any
  # first-use set-up, so a test timed by warm runs can pass its per-test timeout there
  # once (the release lane's pipeline_test.exs:364: 103 ms warm, about 320 ms in a fresh
  # VM).
  test "a control that times out cold on the fresh worker runs once more there, now warm" do
    timed_out = fn id ->
      %{
        outcome(id, :failed)
        | failure: %{kind: :error, exception: ExUnit.TimeoutError, message: "timed out"}
      }
    end

    # The mutant kills; the first control fails; the fresh worker's control times out on
    # its cold first run, then passes; the mutant then runs on a fresh worker of its own.
    fun =
      counted(fn request, n ->
        case n do
          2 -> ran([outcome(@a, :failed)])
          3 -> ran([timed_out.(@a)])
          _ -> answer(request, @a)
        end
      end)

    %{results: %{"m" => result}} =
      Runner.run([job("m", 4)], [{1, :w1}], [control?: true] ++ scripted(fun))

    assert [{:w1, 4, _}, {:w1, 0, _}, {:w1, 0, _}, {:w1, 0, _}, {:w1, 4, _}] = requests()

    assert [{:w1, "the control failed: " <> _}, {:w1, "the control passed on a fresh" <> _}] =
             recycles()

    assert result.status == :killed and result.control == :recovered
  end

  # HOL-610, review round 2 (E1/E2): what the cut-off run left behind (a persistent term,
  # a lock whose `after` never ran) must not decide a verification, so none runs again.
  test "a verification of a cached kill that times out stands as a timeout, run once" do
    timed_out = fn id ->
      %{
        outcome(id, :failed)
        | failure: %{kind: :error, exception: ExUnit.TimeoutError, message: "timed out"}
      }
    end

    # The first run times out; any later run would raise, as left state can make it.
    fun = fn
      %{switch: 0} = request -> answer(request, nil)
      _mutant -> ran([timed_out.(@a)])
    end

    for timed <- [
          fun,
          fn request ->
            if request.switch == 0, do: answer(request, nil), else: %{status: :timeout}
          end
        ] do
      %{results: %{"m" => result}} =
        Runner.run(
          [job("m", 4, selection: :verify)],
          [{1, :w1}],
          [control?: true] ++ scripted(timed)
        )

      assert [{:w1, 4, _}] = requests()
      assert result.status == :killed and result.kill_kind == :timeout
      assert result.control == nil
    end
  end

  test "a verification whose control fails is not decided by a timeout on the fresh worker" do
    timed_out = %{
      outcome(@a, :failed)
      | failure: %{kind: :error, exception: ExUnit.TimeoutError, message: "timed out"}
    }

    # The mutant kills; the control fails on that worker, passes on a fresh one; the
    # mutant then times out there, which settles nothing for a verification.
    fun =
      counted(fn request, n ->
        case n do
          1 -> answer(request, @a)
          2 -> ran([outcome(@a, :failed)])
          3 -> answer(request, nil)
          _ -> ran([timed_out])
        end
      end)

    %{results: %{"m" => result}} =
      Runner.run([job("m", 4, selection: :verify)], [{1, :w1}], [control?: true] ++ scripted(fun))

    assert [{:w1, 4, _}, {:w1, 0, _}, {:w1, 0, _}, {:w1, 4, _}] = requests()
    assert result.status == :killed and result.kill_kind == :timeout
    assert result.control == :recovered
  end

  test "a control that times out on the fresh worker twice is a harness error" do
    timed_out = fn id ->
      %{
        outcome(id, :failed)
        | failure: %{kind: :error, exception: ExUnit.TimeoutError, message: "timed out"}
      }
    end

    fun = fn
      %{switch: 0} -> ran([timed_out.(@a)])
      request -> answer(request, @a)
    end

    %{results: %{"m" => result}} =
      Runner.run([job("m", 4)], [{1, :w1}], [control?: true] ++ scripted(fun))

    # The kill, the control, the fresh worker's control and its one warm rerun: no more.
    assert [{:w1, 4, _}, {:w1, 0, _}, {:w1, 0, _}, {:w1, 0, _}] = requests()
    assert result.status == :harness_error and result.control == :failed
    assert result.reason =~ "test fails without the mutant: test/t_test.exs:3"
  end

  test "a control that passes its deadline or loses its worker is not run again" do
    for answer <- [%{status: :timeout}, %{status: :down, reason: ":killed"}] do
      fun = fn
        %{switch: 0} -> answer
        request -> answer(request, @a)
      end

      %{results: %{"m" => result}} =
        Runner.run([job("m", 4)], [{1, :w1}], [control?: true] ++ scripted(fun))

      assert [{:w1, 4, _}, {:w1, 0, _}, {:w1, 0, _}] = requests()
      assert result.status == :harness_error and result.control == :failed
    end
  end

  test "a control that fails on the fresh worker by an assertion is not run again" do
    fun = fn
      %{switch: 0} -> ran([outcome(@a, :failed)])
      request -> answer(request, @a)
    end

    %{results: %{"m" => result}} =
      Runner.run([job("m", 4)], [{1, :w1}], [control?: true] ++ scripted(fun))

    assert [{:w1, 4, _}, {:w1, 0, _}, {:w1, 0, _}] = requests()
    assert result.status == :harness_error and result.control == :failed
  end

  test "a control that fails on the fresh worker too is a harness error" do
    fun = fn request ->
      ran(for id <- Enum.sort(request.only_test_ids), do: outcome(id, :failed))
    end

    %{results: %{"m" => result}} =
      Runner.run([job("m", 4)], [{1, :w1}], [control?: true] ++ scripted(fun))

    assert result.status == :harness_error and result.kill_kind == nil
    assert result.control == :failed

    assert result.reason ==
             "test fails without the mutant: test/t_test.exs:3; first failure, " <>
               "{T, :\"test a\"}: failed"

    assert result.control_failure == %{
             "status" => "ok",
             "message" => "first failure, {T, :\"test a\"}: failed",
             "tests" => ["test/t_test.exs:3", "test/t_test.exs:7"],
             "failures" => [
               %{"test" => "test/t_test.exs:3", "message" => "failed"},
               %{"test" => "test/t_test.exs:7", "message" => "failed"}
             ],
             "running" => []
           }
  end

  test "a control's failing test keeps what it wrote, cut to its last 4 000 bytes" do
    long = String.duplicate("x", 5_000) <> "end"

    fun = fn request ->
      ran(
        for id <- Enum.sort(request.only_test_ids) do
          failed = outcome(id, :failed)

          %{
            failed
            | failure: Map.put(failed.failure, :output, "fatal: not a git repository\n" <> long)
          }
        end
      )
    end

    %{results: %{"m" => result}} =
      Runner.run([job("m", 4)], [{1, :w1}], [control?: true] ++ scripted(fun))

    assert result.reason =~ "; it wrote: fatal: not a git repository"
    [first | _rest] = result.control_failure["failures"]
    assert first["output"] == "fatal: not a git repository\n" <> long
  end

  test "a control that passes its deadline says so, and what it was running" do
    fun = fn
      %{switch: 0} -> %{status: :timeout, running: [@b], running_modules: [T]}
      request -> answer(request, @a)
    end

    %{results: %{"m" => result}} =
      Runner.run([job("m", 4)], [{1, :w1}], [control?: true] ++ scripted(fun))

    assert result.status == :harness_error and result.control == :failed

    assert result.reason ==
             "test fails without the mutant: the job's tests; the control passed its " <>
               "deadline while running test/t_test.exs:7"

    assert result.control_failure == %{
             "status" => "timeout",
             "message" => "the control passed its deadline while running test/t_test.exs:7",
             "tests" => [],
             "failures" => [],
             "running" => ["test/t_test.exs:7"]
           }
  end

  test "a control whose worker dies says how" do
    fun = fn
      %{switch: 0} -> %{status: :down, reason: ":killed"}
      _mutant -> %{status: :timeout}
    end

    %{results: %{"m" => result}} =
      Runner.run([job("m", 4)], [{1, :w1}], [control?: true] ++ scripted(fun))

    assert result.reason ==
             "test fails without the mutant: the job's tests; the control's worker died: :killed"

    assert result.control_failure["status"] == "down"
    assert result.control_failure["message"] == "the control's worker died: :killed"
  end

  test "a control whose worker dies by a signal names it" do
    fun = fn
      %{switch: 0} -> %{status: :down, reason: "{:exit_status, 137}", signal: "SIGKILL"}
      request -> answer(request, @b)
    end

    %{results: %{"m" => result}} =
      Runner.run([job("m", 4)], [{1, :w1}], [control?: true] ++ scripted(fun))

    assert result.status == :harness_error

    assert result.control_failure["message"] ==
             "the control's worker died by SIGKILL: {:exit_status, 137}"

    assert Error.reason_category(result.reason) == {"control", true}
  end

  test "a kill with no killing test controls with the job's tests" do
    fun = fn
      %{switch: 0} = request -> answer(request, nil)
      _request -> %{status: :timeout}
    end

    %{results: %{"m" => result}} =
      Runner.run([job("m", 4)], [{1, :w1}], [control?: true] ++ scripted(fun))

    # HOL-473: the mutant runs again once its tests have passed with no mutant.
    assert [{:w1, 4, _}, {:w1, 0, [@a, @b]}, {:w1, 4, [@a, @b]}] = requests()
    assert result.kill_kind == :timeout and result.control == :passed

    assert Enum.map(result.tests, &{&1.id, &1.outcome}) ==
             [{"test/t_test.exs:3", nil}, {"test/t_test.exs:7", nil}]
  end

  test "a kill that an earlier test of the job causes fails its control and is never scored" do
    # @a leaves state that makes @b fail whenever @a ran before it on the VM, mutant or
    # not. @b alone passes, so a control of the killing test alone would pass.
    fun = fn request ->
      ids = Enum.sort(request.only_test_ids)
      leak? = @a in ids
      ran(for id <- ids, do: outcome(id, if(leak? and id == @b, do: :failed, else: :passed)))
    end

    %{results: %{"m" => result}} =
      Runner.run([job("m", 4)], [{1, :w1}], [control?: true] ++ scripted(fun))

    assert [{:w1, 4, [@a, @b]}, {:w1, 0, [@a, @b]}, {:w1, 0, [@a, @b]}] = requests()
    assert result.status == :harness_error and result.control == :failed

    assert result.reason ==
             "test fails without the mutant: test/t_test.exs:7; first failure, " <>
               "{T, :\"test b\"}: failed"
  end

  test "a kill in the rest after a strike controls the strike, then the rest" do
    job = job("m", 5, tests: [@k, @a, @b], strike: [@k])
    opts = [control?: true] ++ scripted(&answer(&1, @b))
    %{results: %{"m" => result}} = Runner.run([job], [{1, :w1}], opts)

    assert requests() ==
             [{:w1, 5, [@k]}, {:w1, 5, [@a, @b]}, {:w1, 0, [@k]}, {:w1, 0, [@a, @b]}]

    assert result.status == :killed and result.control == :passed
  end

  # As a worker runs a job with `max_failures: 1`: the tests in sorted order, none
  # reported after the first failure (`killer`, failing while a mutant is on).
  defp stopping(request, killer) do
    ids = Enum.sort(request.only_test_ids)
    {before, rest} = Enum.split_while(ids, &(request.switch == 0 or &1 != killer))

    ran(
      Enum.map(before, &outcome(&1, :passed)) ++
        Enum.map(Enum.take(rest, 1), &outcome(&1, :failed))
    )
  end

  test "a kill's control runs only the tests the kill ran, not the whole selection (E5-1)" do
    # The mutant's run stopped at its first failure, @b: @k never ran with the mutant on,
    # and replaying it made a `suite` kill's control a whole suite run.
    job = job("m", 4, tests: [@a, @b, @k])
    opts = [control?: true] ++ scripted(&stopping(&1, @b))
    %{results: %{"m" => result}} = Runner.run([job], [{1, :w1}], opts)

    assert requests() == [{:w1, 4, [@a, @b, @k]}, {:w1, 0, [@a, @b]}]
    assert result.status == :killed and result.control == :passed
    assert result.killed_by.id == "test/t_test.exs:7"
  end

  test "a struck job's control runs its strike in full and its rest up to the killer" do
    job = job("m", 5, tests: [@k, @a, @b], strike: [@k])
    opts = [control?: true] ++ scripted(&stopping(&1, @a))
    %{results: %{"m" => result}} = Runner.run([job], [{1, :w1}], opts)

    assert requests() ==
             [{:w1, 5, [@k]}, {:w1, 5, [@a, @b]}, {:w1, 0, [@k]}, {:w1, 0, [@a]}]

    assert result.status == :killed and result.control == :passed
  end

  test "a failing narrowed control still runs again on a fresh worker, narrowed the same way" do
    fun =
      counted(fn request, n ->
        if n == 2, do: ran([outcome(@a, :failed)]), else: stopping(request, @a)
      end)

    job = job("m", 4, tests: [@a, @b, @k])

    %{results: %{"m" => result}} =
      Runner.run([job], [{1, :w1}], [control?: true] ++ scripted(fun))

    assert [{:w1, 4, _}, {:w1, 0, [@a]}, {:w1, 0, [@a]}, {:w1, 4, [@a, @b, @k]}] = requests()
    assert result.status == :killed and result.control == :recovered
  end

  test "control_runs/1 keeps every run but the last, narrowed to the tests it reported" do
    reported = fn ids -> ran(Enum.map(ids, &outcome(&1, :passed))) end

    assert Runner.control_runs([{[@a, @b, @k], reported.([@a])}]) == [[@a]]

    assert Runner.control_runs([{[@k], reported.([@k])}, {[@a, @b], reported.([@k, @b])}]) ==
             [[@k], [@b]]

    # A test started but never reported (still running in an async module when the kill
    # stopped the run) ran with the mutant on: it is replayed too, in the run's order.
    unfinished = Map.put(reported.([@k]), :unfinished, [@a])
    assert Runner.control_runs([{[@a, @b, @k], unfinished}]) == [[@a, @k]]

    # No outcomes (a deadline, a dead worker), or none of the run's: replayed in full.
    assert Runner.control_runs([{[@a, @b], %{status: :timeout}}]) == [[@a, @b]]
    assert Runner.control_runs([{[@a, @b], nil}]) == [[@a, @b]]
    assert Runner.control_runs([{[@a, @b], reported.([@k])}]) == [[@a, @b]]
  end

  test "a harness error is retried twice on a recycled worker, then reported" do
    fun = fn _request ->
      %{status: :harness_error, message: "selected 2 tests, ExUnit reported 1"}
    end

    %{results: %{"m" => result}} = Runner.run([job("m", 4)], [{1, :w1}], scripted(fun))

    assert [{:w1, reason}, {:w1, reason}] = recycles()
    assert reason == "harness error: selected 2 tests, ExUnit reported 1"
    assert length(requests()) == 3
    assert result.status == :harness_error
    assert result.reason == "selected 2 tests, ExUnit reported 1"
  end

  test "a harness error that clears on a fresh worker gives the fresh verdict" do
    fun =
      counted(fn request, n ->
        if n == 1, do: %{status: :harness_error, message: "x"}, else: answer(request, nil)
      end)

    %{results: %{"m" => result}} = Runner.run([job("m", 4)], [{1, :w1}], scripted(fun))
    assert result.status == :survived and length(recycles()) == 1
  end

  describe "a worker that dies by a signal with the mutant on (F6, HOL-175)" do
    # The worker recycles itself after a death (`Pool.Worker.recycle_reason/1`), so the
    # mutant's second try is on a fresh worker with no recycle asked for.
    defp died(signal), do: %{status: :down, reason: "{:exit_status, n}", signal: signal}

    # The mutant's job dies by `first`, then answers `second` (a signal or a result).
    defp dies_then(first, second) do
      counted(fn
        %{switch: 0} = request, _n -> answer(request, nil)
        _request, 1 -> died(first)
        _request, _n when is_binary(second) -> died(second)
        request, _n -> second.(request)
      end)
    end

    test "is tried once more on a fresh worker, whose verdict stands" do
      fun = dies_then("SIGKILL", &answer(&1, nil))
      %{results: %{"m" => result}} = Runner.run([job("m", 4)], [{1, :w1}], scripted(fun))

      assert result.status == :survived and result.signals == ["SIGKILL"]
      assert [{:w1, 4, _}, {:w1, 4, _}] = requests()
      assert recycles() == []

      fun = dies_then("SIGTERM", &answer(&1, @b))

      %{results: %{"k" => kill}} =
        Runner.run([job("k", 4)], [{1, :w1}], [control?: true] ++ scripted(fun))

      assert %{status: :killed, kill_kind: :assertion, control: :passed} = kill
      assert kill.signals == ["SIGTERM"]
    end

    test "killed from outside twice (SIGKILL, SIGTERM) is unproven, naming the signal" do
      for signal <- ["SIGKILL", "SIGTERM"] do
        fun = dies_then(signal, signal)

        %{results: %{"m" => result}} =
          Runner.run([job("m", 4)], [{1, :w1}], [control?: true] ++ scripted(fun))

        assert %{status: :unproven, kill_kind: nil, control: nil, origin: :signal} = result
        assert result.signals == [signal, signal]
        assert result.reason =~ "the worker died by #{signal} twice"
        # Never controlled: nothing ran with every mutant off.
        assert Enum.all?(requests(), fn {_pid, switch, _tests} -> switch == 4 end)
      end
    end

    test "a fault the second time (SIGSEGV, SIGABRT) is a crash kill naming the signal" do
      for {first, second} <- [{"SIGSEGV", "SIGSEGV"}, {"SIGKILL", "SIGABRT"}] do
        fun = dies_then(first, second)
        %{results: %{"m" => result}} = Runner.run([job("m", 4)], [{1, :w1}], scripted(fun))

        assert %{status: :killed, kill_kind: :crash, control: :skipped} = result
        assert result.signals == [first, second]
        assert result.reason =~ second
      end
    end

    test "a fault first and an outside signal second is unproven: the second death decides" do
      fun = dies_then("SIGSEGV", "SIGKILL")
      %{results: %{"m" => result}} = Runner.run([job("m", 4)], [{1, :w1}], scripted(fun))

      assert result.status == :unproven and result.signals == ["SIGSEGV", "SIGKILL"]
    end

    test "a death that is no signal (System.halt, a BEAM abort exit) is a crash kill at once" do
      fun = fn _request -> %{status: :down, reason: "{:exit_status, 1}", signal: nil} end
      %{results: %{"m" => result}} = Runner.run([job("m", 4)], [{1, :w1}], scripted(fun))

      assert %{status: :killed, kill_kind: :crash, signals: []} = result
      assert length(requests()) == 1
    end

    test "a boot-lane job whose worker dies by a signal is booted once more" do
      test = self()

      # Switch 1 dies while it boots, switch 2 while its suite runs, every time.
      boot_run = fn switch, opts ->
        send(test, {:boot, switch, opts[:tests]})

        case switch do
          1 -> {:died, "SIGKILL", "worker boot failed to boot (peer): killed"}
          2 -> {:ran, died("SIGTERM")}
        end
      end

      opts = [control?: true, boot_run: boot_run] ++ scripted(&answer(&1, nil))

      jobs =
        for {id, switch} <- [{"boot", 1}, {"run", 2}],
            do: job(id, switch, selection: :boot, boot: [tests: [@a, @b]])

      %{results: results} = Runner.run(jobs, [{:boot, :boot}], opts)

      assert %{status: :unproven, signals: ["SIGKILL", "SIGKILL"], origin: :signal} =
               results["boot"]

      assert results["boot"].reason =~ "SIGKILL twice"
      assert %{status: :unproven, signals: ["SIGTERM", "SIGTERM"]} = results["run"]
      # The suite's tests of the second boot, which died running them.
      assert length(results["run"].tests) == 2
      assert boot_calls() == [1, 1, 2, 2]
    end

    test "a boot-lane job whose second boot settles takes that verdict" do
      calls = :counters.new(1, [])

      boot_run = fn 3, opts ->
        :counters.add(calls, 1, 1)

        if :counters.get(calls, 1) == 1,
          do: {:died, "SIGKILL", "worker boot failed to boot (peer): killed"},
          else: {:ran, answer(%{only_test_ids: MapSet.new(opts[:tests]), switch: 3}, nil)}
      end

      job = job("live", 3, selection: :boot, boot: [tests: [@a, @b]])
      opts = [control?: false, boot_run: boot_run] ++ scripted(&answer(&1, nil))
      %{results: %{"live" => result}} = Runner.run([job], [{:boot, :boot}], opts)

      assert %{status: :survived, signals: ["SIGKILL"]} = result
      # The verdict and its tests are the second boot's.
      assert length(result.tests) == 2
      assert :counters.get(calls, 1) == 2
    end

    test "deaths before a rerun on a fresh worker count, in the order they happened" do
      residue = fn request -> Map.put(answer(request, nil), :residue, ["left state"]) end

      # Died, then a survivor holding state (run again), which dies, then survives.
      fun =
        counted(fn
          _request, 1 -> died("SIGKILL")
          request, 2 -> residue.(request)
          _request, 3 -> died("SIGTERM")
          request, _n -> answer(request, nil)
        end)

      %{results: %{"m" => result}} = Runner.run([job("m", 4)], [{1, :w1}], scripted(fun))

      assert result.status == :survived and result.signals == ["SIGKILL", "SIGTERM"]
    end

    test "deaths before a control recovers on a fresh worker count, in order" do
      mutant = :counters.new(1, [])
      control = :counters.new(1, [])

      # The mutant dies, then kills; its control fails on the warm worker and passes on a
      # fresh one; the mutant, run again there, dies, then kills.
      fun = fn
        %{switch: 0} = request ->
          :counters.add(control, 1, 1)

          if :counters.get(control, 1) == 1,
            do: answer(%{request | switch: 4}, @b),
            else: answer(request, nil)

        request ->
          :counters.add(mutant, 1, 1)

          case :counters.get(mutant, 1) do
            1 -> died("SIGKILL")
            3 -> died("SIGTERM")
            _n -> answer(request, @b)
          end
      end

      %{results: %{"m" => result}} =
        Runner.run([job("m", 4)], [{1, :w1}], [control?: true] ++ scripted(fun))

      assert %{status: :killed, kill_kind: :assertion, control: :recovered} = result
      assert result.signals == ["SIGKILL", "SIGTERM"]
    end

    test "a harness error between two deaths: the second death still decides" do
      fun =
        counted(fn
          _request, 2 -> %{status: :harness_error, message: "x"}
          _request, _n -> died("SIGKILL")
        end)

      %{results: %{"m" => result}} = Runner.run([job("m", 4)], [{1, :w1}], scripted(fun))

      assert result.status == :unproven and result.signals == ["SIGKILL", "SIGKILL"]
      assert [{:w1, "harness error: x"}] = recycles()
      assert length(requests()) == 3
    end

    test "a retried boot keeps each boot's clocks in order, then its own control's" do
      calls = :counters.new(1, [])
      clock = :counters.new(1, [])

      # The first boot dies running its strike; the second kills there (a struck kill,
      # replayed with switch 0 on a boot of its own).
      boot_run = fn
        0, _opts ->
          {:ran, Map.put(ran([outcome(@b, :passed)]), :boot_ms, %{start: 3})}

        2, _opts ->
          :counters.add(calls, 1, 1)

          if :counters.get(calls, 1) == 1,
            do: {:ran, Map.put(died("SIGKILL"), :boot_ms, %{start: 1})},
            else:
              {:ran,
               ran([outcome(@b, :failed)])
               |> Map.put(:runs, [[@b]])
               |> Map.put(:boot_ms, %{start: 2})}
      end

      opts =
        [
          control?: true,
          boot_run: boot_run,
          # Each read 10 ms later: the run's start, the job's start, its end.
          clock: fn ->
            :counters.add(clock, 1, 10)
            :counters.get(clock, 1)
          end
        ] ++ scripted(&answer(&1, nil))

      job = job("k", 2, selection: :boot, boot: [tests: [@a, @b], strike: [@b]])
      %{results: %{"k" => result}} = Runner.run([job], [{:boot, 1}], opts)

      assert %{status: :killed, kill_kind: :assertion, control: :passed} = result
      assert result.signals == ["SIGKILL"]
      assert result.boots == [%{start: 1}, %{start: 2}, %{start: 3}]
      assert result.duration_ms == 10
    end
  end

  test "a worker that fails takes no more jobs; jobs left with no worker are harness errors" do
    fun = fn _request -> {:error, Error.infrastructure("worker 1 failed to boot (setup): db")} end
    %{results: results} = Runner.run([job("a", 1), job("b", 2)], [{1, :w1}], scripted(fun))

    assert results["a"].status == :harness_error
    assert results["a"].reason =~ "the worker failed: worker 1 failed to boot"

    assert results["b"].status == :harness_error and
             results["b"].reason == "no worker left to run it"
  end

  @tag capture_log: true
  test "a job whose process crashes is a harness error and its worker is reused" do
    fun = fn request -> if request.switch == 1, do: raise("boom"), else: answer(request, nil) end
    %{results: results} = Runner.run([job("a", 1), job("b", 2)], [{1, :w1}], scripted(fun))

    assert results["a"].status == :harness_error and results["a"].reason =~ "crashed"
    assert results["b"].status == :survived
  end

  test "--max-mutants runs the first N jobs; the rest are pending with the reason" do
    jobs = [job("a", 1), job("b", 2), job("c", 3)]

    %{results: results, stopped: stopped} =
      Runner.run(jobs, [{1, :w1}], [max_mutants: 1] ++ scripted(&answer(&1, nil)))

    assert stopped == "--max-mutants 1"
    assert results["a"].status == :survived
    assert results["b"].status == :pending and results["b"].reason == "not run: --max-mutants 1"
    assert results["c"].status == :pending
  end

  test "--budget stops dispatch once spent; running jobs finish" do
    clock = :counters.new(1, [])

    opts =
      [
        budget_ms: 10,
        clock: fn -> :counters.get(clock, 1) end
      ] ++
        scripted(fn request ->
          :counters.add(clock, 1, 6)
          answer(request, nil)
        end)

    %{results: results, stopped: stopped} =
      Runner.run([job("a", 1), job("b", 2), job("c", 3)], [{1, :w1}], opts)

    assert stopped == "the budget of 10 ms was spent"
    assert results["a"].status == :survived and results["b"].status == :survived
    assert results["c"].status == :pending
    assert results["c"].reason == "not run: the budget of 10 ms was spent"
  end

  @tag :tmp
  test "--fail-fast stops dispatch once the gate has failed", %{tmp_dir: dir} do
    File.mkdir_p!(Path.join(dir, "lib"))
    {:ok, config} = Config.load(dir, %{})
    jobs = [job("a", 1, core?: true), job("b", 2, core?: true), job("c", 3, core?: true)]
    mutants = Enum.map(jobs, & &1.mutant)

    %{results: results, stopped: stopped} =
      Runner.run(
        jobs,
        [{1, :w1}],
        [fail_fast: {mutants, %{}, config}] ++ scripted(&answer(&1, nil))
      )

    assert stopped == "--fail-fast: the gate has failed"
    assert results["a"].status == :survived
    assert results["b"].status == :pending and results["c"].status == :pending
  end

  @tag :tmp
  test "--fail-fast runs on past a core mutant the build left unproven (D-1)", %{tmp_dir: dir} do
    File.mkdir_p!(Path.join(dir, "lib"))
    {:ok, config} = Config.load(dir, %{})
    jobs = [job("a", 1, core?: true), job("b", 2, core?: true)]
    unproven = mutant("u", nil, true)

    known = %{
      "u" => %Result{
        mutant_id: "u",
        status: :unproven,
        reason: "its function cannot be lifted",
        origin: :build
      }
    }

    %{results: results, stopped: stopped} =
      Runner.run(
        jobs,
        [{1, :w1}],
        [fail_fast: {[unproven | Enum.map(jobs, & &1.mutant)], known, config}] ++
          scripted(&answer(&1, @b))
      )

    # The unproven mutant is known before any mutant runs: fail-fast reacts only to the
    # results of mutants that ran, so every mutant runs and the unproven rule fails the
    # run at the end.
    assert stopped == nil
    assert results["a"].status == :killed and results["b"].status == :killed
  end

  test "a test missing from the inventory is still referenced" do
    ref = Runner.test_ref({X, :"test x"}, %{}, nil, nil)
    assert ref.id == "unknown:1" and ref.module == X
  end

  test "a reconfirmation recycles its worker before it runs" do
    job = job("m", 4, fresh?: true, selection: :reconfirm)
    %{results: %{"m" => result}} = Runner.run([job], [{1, :w1}], scripted(&answer(&1, @b)))

    assert [{:w1, "a fresh worker to reconfirm"}] = recycles()
    assert result.status == :killed and result.selection == :reconfirm
  end

  # A boot lane answering each switch: 0 (the lane's control) with `control`, 1 a boot
  # kill, 2 a test kill by @a, 3 a survivor; each call is reported to the test process
  # with the slot it ran in.
  defp boot_lane(control) do
    test = self()

    fn switch, opts ->
      send(test, {:boot, switch, opts[:tests]})
      send(test, {:slot, switch, opts[:slot]})
      send(test, {:strike, switch, opts[:strike]})

      case switch do
        0 -> control
        1 -> {:killed, :boot, "worker boot failed to boot (start): no"}
        2 -> {:ran, answer(%{only_test_ids: MapSet.new(opts[:tests]), switch: 2}, @a)}
        3 -> {:ran, answer(%{only_test_ids: MapSet.new(opts[:tests]), switch: 3}, nil)}
      end
    end
  end

  defp boot_jobs,
    do:
      for(
        {id, switch} <- [{"stop", 1}, {"kill", 2}, {"live", 3}],
        do: job(id, switch, selection: :boot, boot: [tests: [@a, @b]])
      )

  defp boot_calls do
    receive do
      {:boot, switch, _tests} -> [switch | boot_calls()]
    after
      0 -> []
    end
  end

  test "a boot-lane job runs through the boot lane, uncontrolled without control?" do
    opts = [control?: false, boot_run: boot_lane(:unused)] ++ scripted(&answer(&1, nil))
    %{results: results} = Runner.run(boot_jobs(), [{:boot, :boot}], opts)

    assert requests() == []
    assert boot_calls() == [1, 2, 3]

    assert %{status: :killed, kill_kind: :boot, worker: :boot, control: :skipped, tests: []} =
             results["stop"]

    assert results["stop"].reason =~ "failed to boot (start)"
    assert %{status: :killed, kill_kind: :assertion, control: :skipped} = results["kill"]
    assert results["kill"].killed_by.id == "test/t_test.exs:3"
    assert %{status: :survived, selection: :boot, control: nil} = results["live"]
    assert length(results["live"].tests) == 2
  end

  test "with control? the first boot-lane kill starts the lane's control, which its kills wait for" do
    control = {:ran, answer(%{only_test_ids: MapSet.new([@a, @b]), switch: 0}, nil)}
    test = self()
    on_result = fn {result, _job} -> send(test, {:result, result.mutant_id, result.control}) end
    opts = [control?: true, boot_run: boot_lane(control), on_result: on_result]

    %{results: results} =
      Runner.run(boot_jobs(), [{:boot, :boot}], opts ++ scripted(&answer(&1, nil)))

    # One slot: the kill of "stop" asks for the control, which runs before the next job.
    assert boot_calls() == [1, 0, 2, 3]
    assert %{status: :killed, kill_kind: :boot, control: :passed} = results["stop"]
    assert %{status: :killed, kill_kind: :assertion, control: :passed} = results["kill"]
    assert %{status: :survived, control: nil} = results["live"]

    # No kill is reported before its control has passed.
    assert_received {:result, "stop", :passed}
    assert_received {:result, "kill", :passed}
    assert_received {:result, "live", nil}
  end

  test "a boot-lane kill in the integration lane waits for the lane's control and says so" do
    killed = answer(%{only_test_ids: MapSet.new([@a, @b]), switch: 4}, @b)
    control = {:ran, answer(%{only_test_ids: MapSet.new([@a, @b]), switch: 0}, nil)}
    test = self()

    boot_run = fn switch, opts ->
      send(test, {:boot, switch, opts[:replay]})
      if switch == 0, do: control, else: {:ran, Map.put(killed, :runs, [[@a], [@b]])}
    end

    lane = [tests: [@a, @b], integration: [@b]]
    job = job("int", 4, selection: :boot, tests: [@a, @b], integration: [@b], boot: lane)
    opts = [control?: true, boot_run: boot_run] ++ scripted(&answer(&1, nil))
    %{results: %{"int" => result}} = Runner.run([job], [{:boot, :boot}], opts)

    assert %{status: :killed, test_lane: :integration, control: :passed} = result
    assert_received {:boot, 4, nil}
    assert_received {:boot, 0, nil}
    refute_received {:boot, _switch, _replay}
  end

  test "a boot lane that kills nothing never runs its control" do
    jobs =
      for {id, switch} <- [{"live", 3}, {"also", 3}], do: job(id, switch, boot: [tests: [@a, @b]])

    opts = [control?: true, boot_run: boot_lane(:unused)] ++ scripted(&answer(&1, nil))
    %{results: results} = Runner.run(jobs, [{:boot, :boot}], opts)

    assert boot_calls() == [3, 3]
    assert results["live"].status == :survived and results["also"].status == :survived
  end

  test "a boot lane whose suite fails with every mutant off scores none of its kills" do
    failing = {:ran, ran([outcome(@a, :passed), outcome(@b, :failed)])}
    down = {:error, Error.infrastructure("worker boot failed to boot (setup): no db")}
    no_app = {:killed, :boot, "worker boot failed to boot (start): no"}
    long = String.duplicate("x", 400)
    failure = %{kind: :error, exception: ExUnit.AssertionError, message: long <> "\nsecond"}
    long_failing = {:ran, ran([outcome(@a, :passed), %{outcome(@b, :failed) | failure: failure}])}

    for {control, reason} <- [
          {failing, "test fails without the mutant: test/t_test.exs:7 (failed)"},
          {long_failing, "test/t_test.exs:7 (" <> String.duplicate("x", 300) <> ")"},
          {down, "worker boot failed to boot (setup): no db"},
          {no_app, "the app does not start without the mutant: worker boot failed"}
        ] do
      opts = [control?: true, boot_run: boot_lane(control)] ++ scripted(&answer(&1, nil))
      %{results: results} = Runner.run(boot_jobs(), [{:boot, :boot}], opts)

      assert boot_calls() == [1, 0, 2, 3]

      for id <- ~w(stop kill) do
        assert %{status: :harness_error, control: :failed, kill_kind: nil, killed_by: nil} =
                 results[id]

        assert results[id].reason =~ "the boot lane's control failed: "
        assert results[id].reason =~ reason
      end

      # A survivor ran the whole suite with the mutant on and nothing failed: it stands.
      assert %{status: :survived, control: nil} = results["live"]
    end
  end

  test "boot-lane jobs run at once, one per slot, each told its slot" do
    test = self()

    # Each boot waits until the test lets it finish, so two in flight prove two slots.
    boot_run = fn switch, opts ->
      send(test, {:started, switch, opts[:slot], self()})

      receive do
        :finish -> {:ran, answer(%{only_test_ids: MapSet.new(opts[:tests]), switch: switch}, nil)}
      end
    end

    jobs = for i <- 1..3, do: job("b#{i}", 10 + i, boot: [tests: [@a]])
    opts = [control?: true, boot_run: boot_run] ++ scripted(&answer(&1, nil))
    runner = Task.async(fn -> Runner.run(jobs, [{:boot, 1}, {:boot, 2}], opts) end)

    assert_receive {:started, 11, slot_a, first}
    assert_receive {:started, 12, slot_b, second}
    assert Enum.sort([slot_a, slot_b]) == [1, 2]
    refute_received {:started, 13, _slot, _pid}

    send(first, :finish)
    assert_receive {:started, 13, ^slot_a, third}
    send(second, :finish)
    send(third, :finish)

    %{results: results} = Task.await(runner)
    assert Enum.map(~w(b1 b2 b3), &results[&1].status) == [:survived, :survived, :survived]
    assert Enum.all?(~w(b1 b2 b3), &(results[&1].worker == :boot))
  end

  test "each slot's first kill runs the control on that slot, while the other slots go on" do
    control = {:ran, answer(%{only_test_ids: MapSet.new([@a, @b]), switch: 0}, nil)}
    jobs = boot_jobs() ++ [job("live2", 3, boot: [tests: [@a, @b]])]
    opts = [control?: true, boot_run: boot_lane(control)] ++ scripted(&answer(&1, nil))
    %{results: results} = Runner.run(jobs, [{:boot, 1}, {:boot, 2}], opts)

    # "stop" and "kill" start at once, one per slot, and each kill controls its own slot.
    calls = boot_calls()
    assert Enum.sort(calls) == [0, 0, 1, 2, 3, 3]
    assert hd(calls) in [1, 2]
    assert results["stop"].control == :passed and results["kill"].control == :passed
    slots = slot_list()
    assert Enum.sort(for {0, slot} <- slots, do: slot) == [1, 2]
    assert {1, 1} in slots and {2, 2} in slots
  end

  test "a kill is controlled on its own slot, never by another slot's control" do
    # Slot 2's database holds a row an earlier run left: there @a fails with or without
    # the mutant. Slot 1's control passing proves nothing about slot 2's kills (R5 review).
    test = self()

    boot_run = fn switch, opts ->
      slot = opts[:slot]
      send(test, {:slot, switch, slot})
      if {switch, slot} == {5, 2}, do: wait_for_finish(test)

      case {switch, slot} do
        {_switch, 2} -> {:ran, ran([outcome(@a, :failed), outcome(@b, :passed)])}
        {switch, 1} -> {:ran, answer(%{only_test_ids: MapSet.new([@a, @b]), switch: switch}, @a)}
      end
    end

    jobs = [
      job("kill", 2, selection: :boot, boot: [tests: [@a, @b]]),
      job("polluted", 5, selection: :boot, boot: [tests: [@a, @b]])
    ]

    opts = [control?: true, boot_run: boot_run] ++ scripted(&answer(&1, nil))
    runner = Task.async(fn -> Runner.run(jobs, [{:boot, 1}, {:boot, 2}], opts) end)

    # Slot 2's kill arrives only once slot 1's kill and its control are done.
    assert_receive {:waiting, polluted}
    assert_receive {:slot, 0, 1}
    send(polluted, :finish)
    %{results: results} = Task.await(runner)

    assert %{status: :killed, control: :passed} = results["kill"]
    assert %{status: :harness_error, control: :failed, killed_by: nil} = results["polluted"]
    assert results["polluted"].reason =~ "the boot lane's control failed: "
    assert {0, 2} in slot_list()
  end

  defp wait_for_finish(test) do
    send(test, {:waiting, self()})

    receive do
      :finish -> :ok
    end
  end

  defp slot_list do
    receive do
      {:slot, switch, slot} -> [{switch, slot} | slot_list()]
    after
      0 -> []
    end
  end

  describe "warm-first jobs" do
    defp warm(id, switch), do: job(id, switch, selection: :warm_first, warm_first: true)

    test "a kill, controlled, and a survivor are both deferred to the boot lane, unreported" do
      test = self()
      on_result = fn {result, _job} -> send(test, {:reported, result.mutant_id}) end
      killer = fn request -> answer(request, if(request.switch == 1, do: @a)) end
      opts = [control?: true, on_result: on_result] ++ scripted(killer)

      outcome = Runner.run([warm("dies", 1), warm("lives", 2)], [{1, :w1}], opts)

      # The kill's control ran (switch 0 replayed), yet it does not settle the mutant.
      assert %{status: :killed, selection: :warm_first, control: :passed, kill_kind: :assertion} =
               outcome.deferred["dies"]

      assert 0 in Enum.map(requests(), &elem(&1, 1))
      assert %{status: :survived, selection: :warm_first} = outcome.deferred["lives"]
      assert outcome.results == %{}
      refute_received {:reported, _id}
    end

    test "a timeout kill or a harness error on a warm worker is deferred too" do
      timeout = fn request ->
        if request.switch == 0, do: answer(request, nil), else: %{status: :timeout}
      end

      down = {:error, Error.infrastructure("worker 1 failed to boot (setup): db")}

      outcome =
        Runner.run([warm("slow", 1)], [{1, :w1}], scripted(timeout))

      assert %{status: :killed, kill_kind: :timeout} = outcome.deferred["slow"]
      assert outcome.results == %{}

      outcome = Runner.run([warm("lost", 1)], [{1, :w1}], scripted(fn _ -> down end))
      assert %{status: :harness_error} = outcome.deferred["lost"]
    end

    test "strikes?/1 takes kills other than timeouts" do
      assert Runner.strikes?(%Result{mutant_id: "a", status: :killed, kill_kind: :exception})
      refute Runner.strikes?(%Result{mutant_id: "a", status: :killed, kill_kind: :timeout})
      refute Runner.strikes?(%Result{mutant_id: "a", status: :survived})
      refute Runner.strikes?(%Result{mutant_id: "a", status: :harness_error})
    end
  end

  test "the lane's control runs the whole suite, never a job's strike" do
    control = {:ran, answer(%{only_test_ids: MapSet.new([@a, @b]), switch: 0}, nil)}
    jobs = [job("kill", 2, boot: [tests: [@a, @b], strike: [@b]])]
    opts = [control?: true, boot_run: boot_lane(control)] ++ scripted(&answer(&1, nil))
    %{results: results} = Runner.run(jobs, [{:boot, :boot}], opts)

    assert results["kill"].control == :passed
    assert_received {:strike, 2, [@b]}
    assert_received {:strike, 0, nil}
  end

  describe "struck boot-lane kills" do
    # Boot-lane runs as `BootLane.run/2` reports them (`:runs`): switch 2 kills by @b in
    # its strike ([@b]); switch 4 passes its strike and kills by @a in the rest; switch 6
    # kills by @a in one run of the whole suite. Switch 0 with `:replay` is a struck kill's
    # own control, answered by `replayed`; without, the lane's control, which passes.
    defp struck_lane(replayed) do
      test = self()

      fn switch, opts ->
        send(test, {:struck, switch, opts[:replay], opts[:slot]})

        case {switch, opts[:replay]} do
          {0, nil} -> {:ran, answer(%{only_test_ids: MapSet.new([@a, @b]), switch: 0}, nil)}
          {0, runs} -> replayed.(runs)
          {2, _} -> {:ran, Map.put(ran([outcome(@b, :failed)]), :runs, [[@b]])}
          {4, _} -> {:ran, Map.put(ran(struck_rest()), :runs, [[@b], [@a]])}
          {6, _} -> {:ran, Map.put(ran([outcome(@a, :failed)]), :runs, [[@a, @b]])}
        end
      end
    end

    defp struck_rest, do: [outcome(@b, :passed), outcome(@a, :failed)]

    defp struck_jobs(switches) do
      for {id, switch} <- switches,
          do: job(id, switch, selection: :boot, boot: [tests: [@a, @b], strike: [@b]])
    end

    defp struck_calls do
      receive do
        {:struck, switch, replay, _slot} -> [{switch, replay} | struck_calls()]
      after
        0 -> []
      end
    end

    defp passing(runs),
      do: {:ran, ran(for(tests <- runs, id <- tests, do: outcome(id, :passed)))}

    test "a struck kill replays its own runs without the mutant on a fresh boot" do
      jobs = struck_jobs([{"strike", 2}, {"rest", 4}])
      opts = [control?: true, boot_run: struck_lane(&passing/1)] ++ scripted(&answer(&1, nil))
      %{results: results} = Runner.run(jobs, [{:boot, 1}], opts)

      assert %{status: :killed, control: :passed} = results["strike"]
      assert results["strike"].killed_by.id == "test/t_test.exs:7"
      assert %{status: :killed, control: :passed} = results["rest"]
      assert results["rest"].killed_by.id == "test/t_test.exs:3"

      # Each replays exactly its runs (the strike alone; the strike, then the rest), in
      # its own slot, and the lane's control (a replay of nil) never runs.
      assert struck_calls() == [{2, nil}, {0, [[@b]]}, {4, nil}, {0, [[@b], [@a]]}]
    end

    test "a struck kill's replay runs its rest only up to the test that killed (E5-1)" do
      test = self()

      lane = fn
        0, opts ->
          send(test, {:replay, opts[:replay]})
          passing(opts[:replay])

        8, _opts ->
          rest = [outcome(@k, :passed), outcome(@a, :failed)]
          {:ran, Map.put(ran(rest), :runs, [[@k], [@a, @b]])}
      end

      job = job("rest", 8, selection: :boot, boot: [tests: [@a, @b, @k], strike: [@k]])
      opts = [control?: true, boot_run: lane] ++ scripted(&answer(&1, nil))
      %{results: results} = Runner.run([job], [{:boot, 1}], opts)

      assert %{status: :killed, control: :passed} = results["rest"]
      assert_received {:replay, [[@k], [@a]]}
    end

    test "a struck kill whose test fails first on a fresh boot without the mutant is not scored" do
      # @b passes only after state @a leaves: on a fresh boot, run first, it fails with
      # every mutant off too, so the strike's kill is no verdict.
      replayed = fn [[@b]] -> {:ran, ran([outcome(@b, :failed)])} end
      opts = [control?: true, boot_run: struck_lane(replayed)] ++ scripted(&answer(&1, nil))
      %{results: results} = Runner.run(struck_jobs([{"strike", 2}]), [{:boot, 1}], opts)

      assert %{status: :harness_error, control: :failed, kill_kind: nil, killed_by: nil} =
               results["strike"]

      assert results["strike"].reason ==
               "the kill's own control failed: test fails without the mutant: test/t_test.exs:7 (failed)"
    end

    test "a replay that does not boot, or gives no verdict, fails the kill's control" do
      no_app = fn _runs -> {:killed, :boot, "worker boot failed to boot (start): no"} end
      lost = fn _runs -> {:ran, %{status: :timeout}} end

      for {replayed, reason} <- [
            {no_app, "the app does not start without the mutant: worker boot failed"},
            {lost, "the tests fail without the mutant: the job passed its deadline"}
          ] do
        opts = [control?: true, boot_run: struck_lane(replayed)] ++ scripted(&answer(&1, nil))
        %{results: results} = Runner.run(struck_jobs([{"rest", 4}]), [{:boot, 1}], opts)

        assert %{status: :harness_error, control: :failed} = results["rest"]
        assert results["rest"].reason =~ "the kill's own control failed: " <> reason
      end
    end

    test "a kill that ran the whole suite in one run waits for the lane's control instead" do
      jobs = struck_jobs([{"whole", 6}])
      opts = [control?: true, boot_run: struck_lane(&passing/1)] ++ scripted(&answer(&1, nil))
      %{results: results} = Runner.run(jobs, [{:boot, 1}], opts)

      assert %{status: :killed, control: :passed} = results["whole"]
      assert struck_calls() == [{6, nil}, {0, nil}]
    end

    test "without control? a struck kill is not replayed" do
      opts = [control?: false, boot_run: struck_lane(&passing/1)] ++ scripted(&answer(&1, nil))
      %{results: results} = Runner.run(struck_jobs([{"strike", 2}]), [{:boot, 1}], opts)

      assert %{status: :killed, control: :skipped} = results["strike"]
      assert struck_calls() == [{2, nil}]
    end
  end

  test "an unknown or mistyped option, or a missing inventory, raises" do
    opts = scripted(&answer(&1, nil))

    assert_raise NimbleOptions.ValidationError, ~r/unknown options \[:max_mutant\]/, fn ->
      Runner.run([job("m", 1)], [{1, :w1}], [max_mutant: 1] ++ opts)
    end

    assert_raise NimbleOptions.ValidationError, ~r/:budget_ms/, fn ->
      Runner.run([job("m", 1)], [{1, :w1}], [budget_ms: -1] ++ opts)
    end

    assert_raise NimbleOptions.ValidationError, ~r/required :inventory option/, fn ->
      Runner.run([job("m", 1)], [{1, :w1}], Keyword.delete(opts, :inventory))
    end
  end

  describe "test lanes" do
    test "a mutant only an integration test kills ran every unit test first, and says so" do
      job =
        job("m", 1, tests: [@a, @b, @k], integration: [@k], integration_timeouts: {5_000, 9_000})

      %{results: %{"m" => result}} = Runner.run([job], [{1, :w1}], scripted(&answer(&1, @k)))

      assert result.status == :killed and result.test_lane == :integration
      assert Result.integration_only?(result)
      assert_received {:request, :w1, 1, [@a, @b], 2_000}
      assert_received {:request, :w1, 1, [@k], 9_000}
    end

    test "a kill in the unit lane never runs the integration lane" do
      job =
        job("m", 1, tests: [@a, @b, @k], integration: [@k], integration_timeouts: {5_000, 9_000})

      %{results: %{"m" => result}} = Runner.run([job], [{1, :w1}], scripted(&answer(&1, @a)))

      assert result.status == :killed and result.test_lane == :unit
      refute Result.integration_only?(result)
      assert requests() == [{:w1, 1, [@a, @b]}]
    end

    test "a survivor ran both lanes; its control replays the kill's runs, lanes and all" do
      job = job("s", 1, tests: [@a, @k], integration: [@k], integration_timeouts: {5_000, 9_000})
      %{results: %{"s" => survivor}} = Runner.run([job], [{1, :w1}], scripted(&answer(&1, nil)))
      assert survivor.status == :survived and survivor.test_lane == nil
      assert requests() == [{:w1, 1, [@a]}, {:w1, 1, [@k]}]

      opts = Keyword.put(scripted(&answer(&1, @k)), :control?, true)
      %{results: %{"s" => killed}} = Runner.run([job], [{1, :w1}], opts)
      assert killed.control == :passed and killed.test_lane == :integration
      assert requests() == [{:w1, 1, [@a]}, {:w1, 1, [@k]}, {:w1, 0, [@a]}, {:w1, 0, [@k]}]
    end

    test "limits/2: a run of integration tests only has the integration lane's timeouts" do
      job = job("m", 1, tests: [@a, @k], integration: [@k], integration_timeouts: {5_000, 9_000})
      assert Runner.limits(job, [@k]) == {5_000, 9_000}
      assert Runner.limits(job, [@a, @k]) == {1_000, 2_000}
      assert Runner.limits(job, [@a]) == {1_000, 2_000}
      assert Runner.limits(job("p", 1), [@a]) == {1_000, 2_000}
    end

    test "test_lane/3: only a kill a test made has a lane" do
      job = %{integration: [@k]}
      killed = %{status: :killed, kill_kind: :assertion}
      assert Runner.test_lane(killed, [{[@a], nil}, {[@k], nil}], job) == :integration
      assert Runner.test_lane(killed, [{[@a], nil}], job) == :unit
      assert Runner.test_lane(killed, [{[@k], nil}], %{}) == :unit
      assert Runner.test_lane(%{killed | kill_kind: :boot}, [{[@k], nil}], job) == nil
      assert Runner.test_lane(killed, [], job) == nil
      assert Runner.test_lane(%{status: :survived, kill_kind: nil}, [{[@k], nil}], job) == nil
    end
  end

  describe "a job that removes the sandbox's files (HOL-157)" do
    @describetag :tmp

    # A synced sandbox of a small project, watched as a run watches it.
    defp sandbox(dir) do
      root = Path.join(dir, "project")
      sandbox = Path.join(dir, "sandbox")
      File.mkdir_p!(Path.join(root, "test/tmp"))
      File.write!(Path.join(root, "mix.exs"), "# mix.exs\n")
      File.write!(Path.join(root, "test/test_helper.exs"), "ExUnit.start()\n")
      File.write!(Path.join(root, "test/a_test.exs"), "# a test\n")
      File.write!(Path.join(root, "test/tmp/.gitkeep"), "")
      no_git = fn _args, _dir -> {:error, "fatal: not a git repository"} end
      {:ok, _report} = Juggernaut.Sandbox.sync(root, sandbox: sandbox, git: no_git)
      start_supervised!({Watch, root: root, sandbox: sandbox})
      sandbox
    end

    # The check a run gives its jobs (`Juggernaut.Engine`).
    defp check(sandbox), do: fn -> Watch.take(sandbox) end

    # The mutants' jobs, of which `wipe` removes the sandbox's boot files, as a mutated
    # sync or cleanup run with the sandbox as its working directory would (HOL-157).
    defp wiping(sandbox, wipe) do
      fn request ->
        if request.switch in wipe do
          File.rm!(Path.join(sandbox, "mix.exs"))
          File.rm!(Path.join(sandbox, "test/test_helper.exs"))
        end

        answer(request, nil)
      end
    end

    test "is a sandbox harness error naming the mutant and the files; the run goes on",
         %{tmp_dir: dir} do
      sandbox = sandbox(dir)
      jobs = for i <- 1..4, do: job("m#{i}", i)
      check = check(sandbox)
      opts = Keyword.put(scripted(wiping(sandbox, [2])), :sandbox_check, check)

      %{results: results, stopped: stopped} = Runner.run(jobs, [{1, :w1}], opts)

      assert %Result{status: :harness_error, reason: reason} = results["m2"]

      assert reason ==
               "the sandbox lost 2 files the workers boot from by the end of m2's job " <>
                 "(its mutant, or a job running beside it, removed them): mix.exs, " <>
                 "test/test_helper.exs; they were put back and the run went on"

      assert Error.reason_category(reason) == {"sandbox", false}
      for id <- ["m1", "m3", "m4"], do: assert(results[id].status == :survived)
      assert stopped == nil
      assert Enum.map(requests(), &elem(&1, 1)) == [1, 2, 3, 4]
      assert File.read!(Path.join(sandbox, "test/test_helper.exs")) == "ExUnit.start()\n"
    end

    test "the same files gone again after being put back stop the run", %{tmp_dir: dir} do
      sandbox = sandbox(dir)
      jobs = for i <- 1..5, do: job("m#{i}", i)
      check = check(sandbox)
      opts = Keyword.put(scripted(wiping(sandbox, [2, 3])), :sandbox_check, check)

      %{results: results, stopped: stopped} = Runner.run(jobs, [{1, :w1}], opts)

      assert results["m2"].reason =~ "they were put back and the run went on"

      assert results["m3"].reason ==
               "the sandbox lost 2 files the workers boot from by the end of m3's job " <>
                 "(its mutant, or a job running beside it, removed them): mix.exs, " <>
                 "test/test_helper.exs; they were put back after an earlier job and went again"

      for id <- ["m4", "m5"] do
        assert %Result{status: :pending, reason: "not run: the sandbox lost files after m3"} =
                 results[id]
      end

      assert stopped == "the sandbox lost files"
      assert Enum.map(requests(), &elem(&1, 1)) == [1, 2, 3]
    end

    test "files that could not be put back stop the run, named", %{tmp_dir: dir} do
      sandbox = sandbox(dir)
      check = fn -> {:lost, Enum.map(1..7, &"f#{&1}"), ["f1"]} end
      opts = Keyword.put(scripted(&answer(&1, nil)), :sandbox_check, check)

      %{results: %{"m1" => %Result{reason: reason}, "m2" => pending}, stopped: stopped} =
        Runner.run([job("m1", 1), job("m2", 2)], [{1, :w1}], opts)

      assert reason =~
               ~r/removed them\): f1, f2, f3, f4, f5 and 2 more; they could not be put back: f1\z/

      assert pending.status == :pending
      assert stopped == "the sandbox lost files"
      assert sandbox != ""
    end

    test "a test that tidies its own files is no one's fault: a verdict as before (HOL-162)",
         %{tmp_dir: dir} do
      sandbox = sandbox(dir)
      check = check(sandbox)

      # Every job's tests clean their scratch directory, placeholder and all.
      answer = fn request ->
        File.rm_rf!(Path.join(sandbox, "test/tmp"))
        File.mkdir_p!(Path.join(sandbox, "test/tmp"))
        answer(request, nil)
      end

      jobs = for i <- 1..3, do: job("m#{i}", i)
      opts = Keyword.put(scripted(answer), :sandbox_check, check)
      %{results: results, stopped: nil} = Runner.run(jobs, [{1, :w1}], opts)
      assert Enum.map(results, fn {_id, r} -> r.status end) == [:survived, :survived, :survived]
      assert File.exists?(Path.join(sandbox, "test/tmp/.gitkeep"))
    end

    test "a whole sandbox checks out, run after run" do
      opts = scripted(&answer(&1, nil))

      %{results: results, stopped: nil} =
        Runner.run([job("m1", 1), job("m2", 2)], [{1, :w1}], opts)

      assert results["m2"].status == :survived
      assert Runner.intact() == :ok
    end
  end
end
