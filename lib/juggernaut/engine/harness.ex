defmodule Juggernaut.Engine.Harness do
  @moduledoc """
  What `Juggernaut.Engine` runs outside its own process: the sandbox compile, the pool and
  its workers, the coverage probe, the baseline, the jobs, the reconfirmation and the boot
  lane's held workers. This module is the real one; a request's `:harness` names another
  module with the same callbacks, which is how the engine's own tests drive a whole run
  in one process, with no project compiled and no VM booted (HOL-142). The fixture tests
  run the real one end to end.
  """

  alias Juggernaut.Coverage
  alias Juggernaut.Engine.Reconfirm
  alias Juggernaut.Error
  alias Juggernaut.Pool
  alias Juggernaut.Pool.Baseline
  alias Juggernaut.Pool.Worker
  alias Juggernaut.Result
  alias Juggernaut.Runner
  alias Juggernaut.Runner.BootLane
  alias Juggernaut.Schemata

  @type pool :: Supervisor.supervisor()
  @type worker :: {pos_integer(), GenServer.server()}

  @doc "Builds and compiles the metamutants (`Juggernaut.Schemata.build/3`)."
  @callback build(Path.t(), [Schemata.input()], keyword()) ::
              {:ok, Schemata.result()} | {:error, Error.t()}

  @doc """
  The compile-time inputs of the files of the compiled `sandbox`, as the project at `root`
  names them (`Juggernaut.Schemata.Compile.inputs/3`).
  """
  @callback compile_inputs(Path.t(), Path.t(), keyword()) ::
              {:ok, Juggernaut.Cache.CompileInputs.t()} | {:error, String.t()}

  @doc "Starts a run's own pool (`Juggernaut.Pool.start_link/1`)."
  @callback start_pool(keyword()) :: {:ok, pool()}

  @doc "Stops a pool `start_pool/1` started."
  @callback stop_pool(pool()) :: :ok

  @doc "Waits for every worker's boot (`Juggernaut.Pool.await/1`)."
  @callback await(pool()) :: {:ok, %{pos_integer() => map()}} | {:error, Error.t()}

  @doc "The pool's workers, by index (`Juggernaut.Pool.workers/1`)."
  @callback workers(pool()) :: [worker()]

  @doc "A worker's counters (`Juggernaut.Pool.Worker.stats/1`)."
  @callback stats(GenServer.server()) :: map()

  @doc "Loads the beams a compile changed into a warm worker (`Juggernaut.Pool.Worker.reload/1`)."
  @callback reload(GenServer.server()) :: :ok | {:error, Error.t()}

  @doc "Coverage of the mutants (`Juggernaut.Coverage.run/2`)."
  @callback coverage([Juggernaut.Mutant.t()], keyword()) ::
              {:ok, Coverage.result()} | {:error, Error.t()}

  @doc "The baseline over `tests` (`Juggernaut.Pool.Baseline.run/3`)."
  @callback baseline([worker()], [Baseline.id()], keyword()) ::
              {:ok, map()} | {:error, Error.t()}

  @doc "Runs jobs on workers or boot slots (`Juggernaut.Runner.run/3`)."
  @callback run_jobs([map()], list(), keyword()) :: Runner.outcome()

  @doc "Reconfirms core survivors on fresh workers (`Juggernaut.Engine.Reconfirm.run/4`)."
  @callback reconfirm(map(), [worker()], %{String.t() => Result.t()}, keyword()) ::
              [Result.t()]

  @doc "Starts the boot lane's held workers (`Juggernaut.Runner.BootLane.start_held/2`)."
  @callback start_held([pos_integer()], keyword()) :: %{pos_integer() => pid()}

  @doc "Stops the boot lane's held workers."
  @callback stop_held(%{pos_integer() => pid()}) :: :ok

  @behaviour __MODULE__

  @impl true
  defdelegate build(root, inputs, opts), to: Schemata

  @impl true
  defdelegate compile_inputs(sandbox, root, opts), to: Juggernaut.Schemata.Compile, as: :inputs

  @impl true
  defdelegate start_pool(opts), to: Pool, as: :start_link

  @impl true
  def stop_pool(pool) do
    Process.unlink(pool)
    Supervisor.stop(pool, :shutdown)
  end

  @impl true
  defdelegate await(pool), to: Pool

  @impl true
  defdelegate workers(pool), to: Pool

  @impl true
  defdelegate stats(worker), to: Worker

  @impl true
  defdelegate reload(worker), to: Worker

  @impl true
  defdelegate coverage(mutants, opts), to: Coverage, as: :run

  @impl true
  defdelegate baseline(workers, tests, opts), to: Baseline, as: :run

  @impl true
  defdelegate run_jobs(jobs, workers, opts), to: Runner, as: :run

  @impl true
  defdelegate reconfirm(plan, workers, results, opts), to: Reconfirm, as: :run

  @impl true
  defdelegate start_held(slots, opts), to: BootLane

  @impl true
  defdelegate stop_held(held), to: BootLane
end
