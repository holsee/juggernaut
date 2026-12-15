defmodule Juggernaut.Pool.Baseline do
  @moduledoc """
  The sharded baseline (design notes §10.5, plan I19): the needed tests, every mutant
  off, split across the workers so that every worker runs at least one shard. It proves
  each worker (its partition, its database, its loaded tests) before any mutant runs on
  it, and records each test's duration for scheduling.

  `shards/3` can pack shards longest first by the durations given (an unknown duration
  counts as 0), but a run passes none: each worker gets the same number of tests, dealt
  out by name, however long they take. When there are fewer tests than workers, tests are repeated so
  that no worker is left unproven. Each shard runs with `max_failures: :infinity`.

  A test that fails is run once more on the same worker. Still failing: the baseline
  fails; passing the second time: the baseline is flaky. Both are infrastructure errors
  (exit 3) naming the tests and workers, because a mutant scored against a failing or
  flaky test would be a false kill. A harness error, a deadline passed or a dead peer,
  in the shard or in the re-run of its failed tests, is an infrastructure error too.

  A shard whose run drifts recycles its worker, so the shard runs once more, on the
  fresh peer: the run that proves the worker, and whose failed tests are re-run on that
  same peer, is one that left the worker as it found it. Drift on that second run too
  fails the baseline (exit 3): the suite leaves state behind that a restore cannot put
  back, so no job on the worker could be trusted. That second drift recycled the worker
  too, and the shard's test modules then run on it one at a time, in the shard's order
  (HOL-216). The error says a module left it only when no test of it failed alone that
  passed in the shard (a module failing alone as it did there is said to) and it added a
  name the shard's drift added. Every other such module whose drift is of the shard's
  kind (a name of a kind the shard added one of, when it added names) is a candidate,
  worded as one, the first 5 with what they left; with neither, the error says that no
  module did. The search stops at a module run that says nothing, and the error is then
  as before. It costs at most one more run of the shard, on a run that fails anyway, and
  a worker recycle for each module whose run alone drifts.
  """

  alias Juggernaut.Error
  alias Juggernaut.Failures
  alias Juggernaut.Pool.Worker

  @type id :: {module(), atom()}

  @doc """
  Runs `tests` on the `workers` (`[{index, pid}]`). Options: `:durations` (µs by test
  id, for packing), `:inventory` (each test's `file`, to name the file whose tests left
  drift), `:seed` (0), `:timeout_ms` (per test, 60 000), `:deadline_ms` (per
  shard, default the sum of the per-test timeouts). Returns the measured duration of each
  test (µs) and each shard's worker, size, clock and counts, with `drift` the drift of
  a first run that recycled the worker (`[]` when none did).
  """
  @spec run([{pos_integer(), GenServer.server()}], [id()], keyword()) ::
          {:ok, %{durations: %{id() => non_neg_integer()}, shards: [map()]}} | {:error, Error.t()}
  def run(workers, tests, opts \\ []) do
    shards = shards(tests, Keyword.get(opts, :durations, %{}), length(workers))

    workers
    |> Enum.zip(shards)
    |> Task.async_stream(
      fn {{index, pid}, shard} -> {index, shard, run_shard(pid, shard, opts)} end,
      timeout: :infinity,
      max_concurrency: max(length(workers), 1)
    )
    |> Enum.map(fn {:ok, shard_result} -> shard_result end)
    |> verdict()
  end

  defp run_shard(pid, shard, opts) do
    timeout_ms = Keyword.get(opts, :timeout_ms, 60_000)

    job = %{
      only_test_ids: MapSet.new(shard),
      switch: 0,
      seed: Keyword.get(opts, :seed, 0),
      timeout_ms: timeout_ms,
      max_failures: :infinity
    }

    deadline = Keyword.get(opts, :deadline_ms, timeout_ms * max(length(shard), 1))

    with {:ok, first} <- proving_run(pid, job, deadline, shard, opts) do
      rerun_failed(pid, job, deadline, first)
    end
  end

  defp proving_run(pid, job, deadline, shard, opts) do
    case Worker.run(pid, job, deadline) do
      {:ok, %{status: :ok, drift: [_ | _] = drift}} ->
        with {:ok, again} <- Worker.run(pid, job, deadline),
             do: {:ok, again |> Map.put(:recycled_for, drift) |> left_by(pid, job, shard, opts)}

      other ->
        other
    end
  end

  # A run that drifted on the fresh worker: the shard's modules run alone, in its order,
  # on the worker that drift recycled (`culprit`: nil when a run says nothing). One left
  # it only when no test of it failed alone that passed in that run and it added a name
  # that run added: that is the only fact a run shows (R1, R2 of the 0.6.1 review: a
  # module whose tests fail alone may leak on their failure path, and one may leave
  # state another module of the shard removes). Every other module that left state of
  # the same kind is a candidate, and the search goes on past it: a leak may show only
  # alone, or a name be unique per run (R4, R9, R13, and N1d of the review's rounds 2 to
  # 4). Each module runs once.
  defp left_by(%{status: :ok, drift: [_ | _]} = again, pid, job, shard, opts) do
    culprit =
      shard
      |> Enum.map(&test_module/1)
      |> Enum.uniq()
      |> search(pid, job, shard, again, [])

    Map.put(again, :culprit, culprit_named(culprit, opts[:inventory] || %{}))
  end

  defp left_by(again, _pid, _job, _shard, _opts), do: again

  # `kept`: the candidates so far, last first.
  defp search([], _pid, _job, _shard, _again, []), do: :none
  defp search([], _pid, _job, _shard, _again, kept), do: {:kind, Enum.reverse(kept)}

  defp search([module | modules], pid, job, shard, again, kept) do
    case module_drift(pid, job, shard, module, again) do
      {:same, found} -> {:same, found}
      {:other, found} -> search(modules, pid, job, shard, again, [found | kept])
      :skip -> search(modules, pid, job, shard, again, kept)
      :stop -> :stop
    end
  end

  # `{:same, found}` when `module`'s tests, run alone, gave the results they gave in the
  # shard's run `again` (none failing that passed there) and added a name that run added;
  # `{:other, found}` when they gave those results and left state of its kind; :skip when
  # they left nothing of it, or failed where they passed in the shard; :stop when the run
  # says nothing (a harness error, a deadline passed, a dead peer, a worker error).
  # `found`: the module, its first test, its drift, and whether its tests failed alone
  # (as they did in the shard: a leak on a failure path, V6 of the 0.6.1 review).
  defp module_drift(pid, job, shard, module, again) do
    ids = Enum.filter(shard, &(test_module(&1) == module))

    case Worker.run(pid, %{job | only_test_ids: MapSet.new(ids)}, job.timeout_ms * length(ids)) do
      {:ok, %{status: :ok, drift: [_ | _] = drift} = alone} ->
        cond do
          failed_ids(alone) -- failed_ids(again) != [] -> :skip
          same_name?(drift, again.drift) -> {:same, found(module, ids, drift, alone)}
          same_kind?(drift, again.drift) -> {:other, found(module, ids, drift, alone)}
          true -> :skip
        end

      {:ok, %{status: :ok}} ->
        :skip

      _other ->
        :stop
    end
  end

  defp found(module, ids, drift, alone), do: {module, hd(ids), drift, failed_ids(alone) != []}

  @doc false
  # Whether the drift `alone` added a name (registered names, named tables, modules) that
  # the drift `shard` added too.
  @spec same_name?([String.t()], [String.t()]) :: boolean()
  def same_name?(alone, shard),
    do: not MapSet.disjoint?(elem(marks(alone), 0), elem(marks(shard), 0))

  @doc false
  # Whether the drift `alone` is of a kind of `shard`'s (`Juggernaut.Peer.Health.drift/2`:
  # processes, ETS tables, the supervision tree...): when `shard` added names, a name of a
  # kind it added one of, as a process leak comes with most.
  @spec same_kind?([String.t()], [String.t()]) :: boolean()
  def same_kind?(alone, shard) do
    {alone_items, alone_kinds} = marks(alone)
    {shard_items, shard_kinds} = marks(shard)

    if MapSet.size(shard_items) > 0,
      do: not MapSet.disjoint?(name_kinds(alone_items), name_kinds(shard_items)),
      else: not MapSet.disjoint?(alone_kinds, shard_kinds)
  end

  defp name_kinds(items), do: MapSet.new(items, &elem(&1, 0))

  defp marks(drift) do
    parsed = Enum.map(drift, &mark/1)

    {parsed |> Enum.flat_map(&elem(&1, 1)) |> MapSet.new(),
     parsed |> Enum.map(&elem(&1, 0)) |> MapSet.new()}
  end

  # A reason's kind, and the names a set drift added, each with its kind.
  defp mark(reason) do
    case Regex.run(~r/^(.+?) drifted: added \[(.*?)\], removed/, reason) do
      [_all, kind, added] ->
        {kind, for(item <- String.split(added, ", ", trim: true), do: {kind, item})}

      nil ->
        {kind(reason), []}
    end
  end

  # How each reason of `Juggernaut.Peer.Health.drift/2` that is not a set drift (`mark/1`
  # reads the kind of those) starts, and its kind; a reason that starts otherwise is a
  # kind of its own.
  @kinds [
    {"ETS tables", "ETS tables"},
    {"Logger level and handlers", "Logger level and handlers"},
    {"Ecto sandbox owners", "Ecto sandbox owners"},
    {"new processes", "processes"},
    {"processes", "processes"},
    {"ports", "ports"},
    {"supervision tree", "supervision tree"}
  ]

  defp kind(reason),
    do:
      Enum.find_value(@kinds, reason, fn {start, kind} ->
        String.starts_with?(reason, start) && kind
      end)

  # Candidates shown with what they left; past them, only their files.
  @shown 5

  defp culprit_named({:same, {_m, _id, drift, failing} = found}, inventory) do
    said = if failing, do: failing(true) <> ",", else: ""
    "#{file(found, inventory)}#{said} left it: " <> Enum.join(drift, "; ")
  end

  # Candidates, not a culprit: which one left the shard's state, no run says.
  defp culprit_named({:kind, [found]}, inventory),
    do: "a candidate, #{ran([found])}, left state of the same kind: " <> left(found, inventory)

  defp culprit_named({:kind, candidates}, inventory) do
    {shown, more} = Enum.split(candidates, @shown)

    "#{length(candidates)} candidates, each #{ran(candidates)}, left state of the same " <>
      "kind: " <>
      Enum.map_join(shown, " -- ", &left(&1, inventory)) <>
      if(more == [],
        do: "",
        else:
          " -- and #{length(more)} more: " <> Enum.map_join(more, ", ", &marked(&1, inventory))
      )
  end

  # Modules whose tests failed alone as in the shard were run too.
  defp culprit_named(:none, _inventory),
    do: "no module, run alone with no test failing that passed in the shard, left the same state"

  defp culprit_named(:stop, _inventory), do: nil

  # What the named modules' runs alone had in common with the shard's run: what the code
  # checks, not more.
  defp ran(found) do
    if Enum.any?(found, &elem(&1, 3)),
      do: "run alone with no test failing that passed in the shard",
      else: "run alone with its tests passing"
  end

  # A test of it: the leak may be on one that passed alone (V4 of the 0.6.1 review).
  defp failing(true), do: ", a test of it failing alone as in the shard"
  defp failing(false), do: ""

  defp left({_module, _id, drift, _failing} = found, inventory),
    do: "#{marked(found, inventory)}: " <> Enum.join(drift, "; ")

  defp marked({_module, _id, _drift, failing} = found, inventory),
    do: file(found, inventory) <> failing(failing)

  defp file({module, id, _drift, _failing}, inventory) do
    case inventory do
      %{^id => %{file: file}} -> "#{file} (#{inspect(module)})"
      _other -> inspect(module)
    end
  end

  defp rerun_failed(pid, job, deadline, %{status: :ok} = first) do
    case failed_ids(first) do
      [] ->
        {:ok, %{first: first, again: nil}}

      ids ->
        with {:ok, again} <- Worker.run(pid, %{job | only_test_ids: MapSet.new(ids)}, deadline) do
          {:ok, %{first: first, again: again}}
        end
    end
  end

  defp rerun_failed(_pid, _job, _deadline, first), do: {:ok, %{first: first, again: nil}}

  defp failed_ids(result),
    do: for(%{state: state, id: id} <- result.outcomes, state in [:failed, :invalid], do: id)

  @doc """
  `tests` packed into `n` shards, longest first by `durations` (each test to the shard
  with the least total so far, the lower index on a tie). Every shard gets at least one
  test while there are tests: with fewer tests than shards, tests are repeated in order.
  """
  @spec shards([id()], %{id() => non_neg_integer()}, pos_integer()) :: [[id()]]
  def shards([], _durations, n), do: List.duplicate([], n)

  def shards(tests, durations, n) do
    tests = Enum.uniq(tests)
    padded = tests |> Stream.cycle() |> Enum.take(max(n, length(tests)))

    padded
    |> Enum.sort_by(&{-Map.get(durations, &1, 0), &1})
    |> Enum.reduce(List.duplicate({0, []}, n), &place(&1, &2, durations))
    |> Enum.map(fn {_load, shard} -> Enum.reverse(shard) end)
  end

  defp place(test, bins, durations) do
    {_bin, index} =
      bins
      |> Enum.with_index()
      |> Enum.min_by(fn {{load, shard}, index} -> {load, length(shard), index} end)

    List.update_at(bins, index, fn {load, shard} ->
      {load + Map.get(durations, test, 0), [test | shard]}
    end)
  end

  @doc false
  @spec verdict([{pos_integer(), [id()], {:ok, map()} | {:error, Error.t()}}]) ::
          {:ok, map()} | {:error, Error.t()}
  def verdict(results) do
    with :ok <- infrastructure(results),
         :ok <- harness(results),
         :ok <- drift(results),
         :ok <- failures(results) do
      {:ok, %{durations: durations(results), shards: Enum.map(results, &shard_summary/1)}}
    end
  end

  defp infrastructure(results) do
    case Enum.find(results, &match?({_index, _shard, {:error, _error}}, &1)) do
      nil -> :ok
      {_index, _shard, {:error, error}} -> {:error, error}
    end
  end

  defp harness(results) do
    broken =
      for {index, _shard, {:ok, runs}} <- results,
          {run, %{status: status} = result} <- [first: runs.first, again: runs.again],
          status != :ok,
          do: {index, run, Map.get(result, :message) || status}

    if broken == [],
      do: :ok,
      else:
        baseline_error(
          "the baseline could not run on every worker",
          broken,
          "",
          # A deadline passed or a worker died: a loaded host, which a retry can outlast.
          Enum.all?(broken, fn {_index, _run, why} -> why in [:timeout, :down] end)
        )
  end

  defp drift(results) do
    drifted =
      for {index, shard, {:ok, %{first: %{drift: [_ | _] = drift} = first}}} <- results,
          do: drifted_shard(index, shard, drift) <> culprit(first)

    if drifted == [] do
      :ok
    else
      message = "the baseline drifts on a fresh worker: " <> Enum.join(drifted, " | ")

      {:error,
       Error.infrastructure(message, %{
         category: "baseline",
         retry: false,
         phase: "baseline",
         tests: message
       })}
    end
  end

  # Names the test modules whose run left the state, so that it can be found.
  defp drifted_shard(index, shard, drift) do
    modules = shard |> Enum.map(&test_module/1) |> Enum.uniq()

    "worker #{index}, after the #{length(shard)} tests of #{inspect(modules, limit: 10)}: " <>
      Enum.join(drift, "; ")
  end

  defp culprit(%{culprit: named}) when is_binary(named),
    do: ". Run on a fresh worker one test module at a time, " <> named

  defp culprit(_first), do: ""

  defp test_module({module, _name}), do: module
  defp test_module(test), do: test

  defp failures(results) do
    {failing, flaky} =
      for {index, _shard, {:ok, %{again: %{} = again}}} <- results,
          %{state: state} = outcome <- again.outcomes,
          reduce: {[], []} do
        {failing, flaky} when state in [:failed, :invalid] ->
          {[{index, outcome} | failing], flaky}

        {failing, flaky} ->
          {failing, [{index, outcome} | flaky]}
      end

    cond do
      failing != [] ->
        failing = Enum.reverse(failing)

        failing_error(
          "tests fail with every mutant off",
          failing,
          Enum.map(failing, &elem(&1, 1)),
          false
        )

      flaky != [] ->
        flaky = Enum.reverse(flaky)
        # The run that passed has no failure to show: the first run's has.
        failing_error(
          "flaky baseline: tests failed, then passed",
          flaky,
          first_failures(results, flaky),
          true
        )

      true ->
        :ok
    end
  end

  defp first_failures(results, flaky) do
    wanted = MapSet.new(flaky, fn {index, outcome} -> {index, outcome.id} end)

    for {index, _shard, {:ok, %{first: first}}} <- results,
        %{id: id} = outcome <- first.outcomes,
        MapSet.member?(wanted, {index, id}),
        do: outcome
  end

  # Failing tests as `{worker, test id}`, then why the first of `outcomes` failed.
  defp failing_error(message, pairs, outcomes, retry) do
    detail = for {index, outcome} <- pairs, do: {index, outcome.id}
    baseline_error(message, detail, Failures.first(outcomes), retry)
  end

  # A flaky baseline is retried as a whole: it may pass, but its flaky tests stay flaky.
  defp baseline_error(message, detail, why, retry) do
    {:error,
     Error.infrastructure("#{message}: #{inspect(detail, limit: 20)}" <> why, %{
       category: "baseline",
       retry: retry,
       phase: "baseline",
       tests: inspect(detail, limit: 50)
     })}
  end

  defp durations(results) do
    for {_index, _shard, {:ok, %{first: first}}} <- results,
        %{id: id, time_us: us} <- first.outcomes,
        reduce: %{},
        do: (acc -> Map.update(acc, id, us, &max(&1, us)))
  end

  defp shard_summary({index, shard, {:ok, %{first: first}}}) do
    %{
      worker: index,
      tests: length(shard),
      us: first.us,
      counts: first.counts,
      drift: Map.get(first, :recycled_for, [])
    }
  end
end
