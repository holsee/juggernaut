defmodule Juggernaut.FakeHarness do
  @moduledoc """
  A `Juggernaut.Engine.Harness` that runs in the calling process, with no project compiled
  and no VM booted, so the engine's own tests can drive a whole run (HOL-142).

  A test scripts it with `script/1`: a map of callback name to function, over the
  defaults below, kept in the process dictionary (the engine calls its harness from the
  process that called `Juggernaut.Engine.run/1`). `calls/0` lists the calls made, in
  order, as `{name, args}`.

  The defaults behave like a healthy pool of one worker:

    * `build/3` gives each mutant its own switch and site, compiling every one;
    * `await/1` boots one worker that knows the tests in `script.tests` (by default
      `DemoTest."test sign"` in `test/demo_test.exs`) and no boot set (`script.boot_sites`);
    * `coverage/2` is `Juggernaut.Coverage.run/2` with the probe replaced: each runnable
      test file hits the site of every mutant for which `script.hits.(mutant)` gives
      labels (by default the first test);
    * `baseline/3` passes, 1 ms per test;
    * `run_jobs/3` gives each job the status `script.verdict.(job)` (`:killed` by
      default, or `{:killed, kill_kind}`) by its first test, a warm-first job's result in `deferred`, and the
      footprint of the mutant's function when `footprint?`;
    * `reconfirm/4` confirms nothing (`[]`); the held workers are `:held`.
  """

  @behaviour Juggernaut.Engine.Harness

  alias Juggernaut.Cache.CompileInputs
  alias Juggernaut.Coverage
  alias Juggernaut.Coverage.Index
  alias Juggernaut.Result
  alias Juggernaut.TestRef

  @key __MODULE__
  @test {DemoTest, :"test sign"}

  @doc "The test id the default script knows."
  def test_id, do: @test

  @doc "Scripts the harness for this process: `overrides` over the defaults."
  def script(overrides \\ %{}) do
    Process.put(@key, Map.merge(defaults(), Map.new(overrides)))
    Process.put({@key, :calls}, [])
    :ok
  end

  @doc "The calls made since `script/1`, in order."
  def calls, do: Process.get({@key, :calls}, []) |> Enum.reverse()

  @doc "The names of the calls made, in order."
  def call_names, do: Enum.map(calls(), &elem(&1, 0))

  defp defaults do
    %{
      tests: %{@test => %{file: "test/demo_test.exs", excluded?: false, tags: []}},
      boot_sites: [],
      test_graph: %{},
      test_externals: %{},
      hits: fn _mutant -> [{:test, @test}] end,
      verdict: fn _job -> :killed end,
      build: &default_build/3,
      compile_inputs: fn _sandbox, _root, _opts -> {:ok, CompileInputs.new(%{}, %{})} end,
      start_pool: fn _opts -> {:ok, :fake_pool} end,
      stop_pool: fn _pool -> :ok end,
      await: fn _pool -> {:ok, %{1 => info()}} end,
      workers: fn _pool -> [{1, :fake_worker}] end,
      stats: fn _worker -> %{recycles: []} end,
      reload: fn _worker -> :ok end,
      coverage: &default_coverage/2,
      baseline: fn _workers, tests, _opts -> {:ok, %{durations: Map.new(tests, &{&1, 1_000})}} end,
      run_jobs: &default_run_jobs/3,
      reconfirm: fn _plan, _workers, _results, _opts -> [] end,
      start_held: fn slots, _opts -> Map.new(slots, &{&1, :held}) end,
      stop_held: fn _held -> :ok end
    }
  end

  defp setting(name), do: Map.fetch!(Process.get(@key) || defaults(), name)

  defp call(name, args) do
    Process.put({@key, :calls}, [{name, args} | Process.get({@key, :calls}, [])])
    apply(setting(name), args)
  end

  @doc "The boot info of the scripted worker."
  def info,
    do: %{
      tests: setting(:tests),
      boot_sites: setting(:boot_sites),
      compile: test_compile(setting(:test_graph))
    }

  # A `test_graph: nil` script stands for workers that traced nothing.
  defp test_compile(nil), do: nil
  defp test_compile(graph), do: %{graph: graph, externals: setting(:test_externals)}

  @impl true
  def build(root, inputs, opts), do: call(:build, [root, inputs, opts])
  @impl true
  def compile_inputs(sandbox, root, opts), do: call(:compile_inputs, [sandbox, root, opts])
  @impl true
  def start_pool(opts), do: call(:start_pool, [opts])
  @impl true
  def stop_pool(pool), do: call(:stop_pool, [pool])
  @impl true
  def await(pool), do: call(:await, [pool])
  @impl true
  def workers(pool), do: call(:workers, [pool])
  @impl true
  def stats(worker), do: call(:stats, [worker])
  @impl true
  def reload(worker), do: call(:reload, [worker])
  @impl true
  def coverage(mutants, opts), do: call(:coverage, [mutants, opts])
  @impl true
  def baseline(workers, tests, opts), do: call(:baseline, [workers, tests, opts])
  @impl true
  def run_jobs(jobs, workers, opts), do: call(:run_jobs, [jobs, workers, opts])
  @impl true
  def reconfirm(plan, workers, results, opts),
    do: call(:reconfirm, [plan, workers, results, opts])

  @impl true
  def start_held(slots, opts), do: call(:start_held, [slots, opts])
  @impl true
  def stop_held(held), do: call(:stop_held, [held])

  @doc "Every mutant compiles, each on its own switch and site."
  def default_build(_root, inputs, _opts) do
    mutants =
      inputs
      |> Enum.flat_map(& &1.mutants)
      |> Enum.with_index(1)
      |> Enum.map(fn {mutant, switch} -> %{mutant | switch: switch} end)

    {:ok,
     %{
       mutants: mutants,
       excluded: [],
       sites: Map.new(mutants, &{&1.switch, [&1.switch]}),
       files: Enum.map(inputs, & &1.file),
       compiles: [],
       written: [],
       overrides: %{}
     }}
  end

  @doc "`Juggernaut.Coverage.run/2` with the scripted hits in place of the probe."
  def default_coverage(mutants, opts) do
    info = Keyword.fetch!(opts, :info)

    current =
      opts
      |> Keyword.fetch!(:current)
      |> Map.put(:keys, Index.keys_by_source(mutants))
      |> Map.put(:key_functions, Index.key_functions(mutants))

    inventory = Coverage.inventory(info.tests)
    site_mutants = Coverage.site_mutants(Keyword.fetch!(opts, :sites), mutants)
    hits = setting(:hits)

    records =
      Map.new(inventory, fn {file, _tests} ->
        probed = %{
          hits: for(m <- mutants, label <- hits.(m), do: {m.switch, label}),
          us: 0,
          tests: 1,
          worker: 1,
          drift: []
        }

        {file, Index.record(probed, file, current, site_mutants)}
      end)

    index = Index.update(Keyword.get(opts, :index), current, records)
    boot = Coverage.boot_keys(info.boot_sites, site_mutants)

    {:ok,
     %{
       index: index,
       selections: Coverage.selections(mutants, Index.labels(index), boot, inventory),
       probed: %{},
       stale: {:files, %{}}
     }}
  end

  @doc "Each job's scripted verdict, as `Juggernaut.Runner.run/3` reports it."
  def default_run_jobs(jobs, _workers, opts) do
    verdict = setting(:verdict)
    on_result = Keyword.get(opts, :on_result, fn _ -> :ok end)

    {results, deferred} =
      Enum.reduce(jobs, {%{}, %{}}, fn job, {results, deferred} ->
        result = result(job, verdict.(job), Keyword.get(opts, :control?, false))

        if Map.get(job, :warm_first, false) do
          {results, Map.put(deferred, result.mutant_id, result)}
        else
          on_result.({result, job})
          {Map.put(results, result.mutant_id, result), deferred}
        end
      end)

    footprints =
      if Keyword.get(opts, :footprint?, false),
        do: Map.new(jobs, &{&1.mutant.id, [footprint(&1.mutant)]}),
        else: %{}

    %{results: results, deferred: deferred, stopped: nil, footprints: footprints}
  end

  defp footprint(%{function: {name, arity}} = mutant),
    do: {mutant.file, mutant.module, name, arity}

  # A verdict is a status, or `{:killed, kill_kind}` for a kill of another kind than
  # `:assertion`.
  defp result(job, {:killed, kind}, control?),
    do: %{result(job, :killed, control?) | kill_kind: kind}

  defp result(job, status, control?) do
    # A boot-lane job runs its strike first, as the real boot lane does.
    strike = if is_list(job[:boot]), do: Keyword.get(job.boot, :strike, []), else: []
    [first | _] = tests = Enum.map(strike ++ job.tests, &ref/1) ++ [ref(@test)]

    %Result{
      mutant_id: job.mutant.id,
      status: status,
      selection: job.selection,
      tests: Enum.uniq(tests),
      kill_kind: if(status == :killed, do: :assertion),
      test_lane: if(status == :killed, do: :unit),
      killed_by: if(status == :killed, do: first),
      control: if(status == :killed and control?, do: :passed),
      worker: 1,
      duration_ms: 5
    }
  end

  # A test the script knows is in its own file; any other in `test/demo_test.exs`.
  defp ref({module, name} = id) do
    file = get_in(setting(:tests), [id, :file]) || "test/demo_test.exs"
    ref(module, name, file)
  end

  defp ref(module, name, file),
    do: %TestRef{
      id: file <> ":1",
      module: module,
      name: name,
      file: file,
      line: 1,
      duration_ms: 1,
      outcome: :passed
    }
end
