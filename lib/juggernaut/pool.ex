defmodule Juggernaut.Pool do
  @default_templates [{"MIX_TEST_PARTITION", "${MIX_TEST_PARTITION}_jg{worker}"}]

  @opts NimbleOptions.new!(
          size: [
            type: :pos_integer,
            required: true,
            doc: "The number of workers (a run takes it from `options/2`, within the budget)."
          ],
          templates: [
            type: {:list, {:tuple, [:string, :string]}},
            default: @default_templates,
            doc: "The `env` templates, rendered per worker."
          ],
          controller_env: [
            type: {:map, :string, :string},
            doc: "The controller's environment the templates read (default `System.get_env/0`)."
          ]
        )

  @moduledoc """
  The warm pool: a supervisor of `Juggernaut.Pool.Worker`s, one `:peer` each, all booted
  in the sandbox at once (design notes §10.5).

  Each worker gets its own environment from the configured `env` templates
  (`Juggernaut.Pool.Env.render/3`), so with the default template every worker has its
  own `MIX_TEST_PARTITION` and its own test database. `await/2` waits for every boot and
  then proves the partitions (`check_partitions/2`): every worker must see exactly the
  environment it was given, and no two workers may use the same database. A boot that
  fails, or a partition that does not hold, is an infrastructure error (exit 3).

  Options of `start_link/1` (validated; a wrong one raises `NimbleOptions.ValidationError`
  naming it):

  #{NimbleOptions.docs(@opts)}

  Every other option is passed to each worker (`Juggernaut.Pool.Worker`), which
  validates it.
  """

  use Supervisor

  alias Juggernaut.Config
  alias Juggernaut.Error
  alias Juggernaut.Pool.Env
  alias Juggernaut.Pool.Worker

  @doc "Starts the pool and every worker's boot. Use `await/2` before running jobs."
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts) do
    {pool_opts, worker_opts} = Keyword.split(opts, Keyword.keys(@opts.schema))
    pool_opts = NimbleOptions.validate!(pool_opts, @opts)
    Supervisor.start_link(__MODULE__, {Map.new(pool_opts), worker_opts})
  end

  @impl Supervisor
  def init({%{size: size, templates: templates} = pool_opts, opts}) do
    env = Map.get_lazy(pool_opts, :controller_env, &System.get_env/0)

    children =
      for index <- 1..size do
        {Worker, Keyword.merge(opts, index: index, env: Env.render(templates, index, env))}
      end

    Supervisor.init(children, strategy: :one_for_one, max_restarts: size, max_seconds: 60)
  end

  @doc """
  The pool options a run's config gives: `size` within the connection budget
  (`Juggernaut.Pool.Env.size/3`, a budget below one worker is a config error; `reserve`
  peers' room kept out of it), the `env` templates and each peer's `schedulers`. Merge the
  sandbox and worker options in and pass the result to `start_link/1`. With `spares` on,
  each worker keeps a parked spare once it has recycled (`Juggernaut.Pool.Worker`,
  `spare: :after_recycle`).
  """
  @spec options(Config.t(), pos_integer(), non_neg_integer()) ::
          {:ok, keyword()} | {:error, Error.t()}
  def options(%Config{} = config, schedulers, reserve \\ 0) do
    with {:ok, size} <- Env.size(config, schedulers, reserve) do
      {:ok,
       [
         size: size,
         templates: config.env,
         schedulers: config.worker_schedulers,
         spare: if(config.spares, do: :after_recycle, else: :never)
       ]}
    end
  end

  @doc "The workers, by index."
  @spec workers(Supervisor.supervisor()) :: [{pos_integer(), pid()}]
  def workers(pool) do
    pool
    |> Supervisor.which_children()
    |> Enum.map(fn {{Worker, index}, pid, _type, _modules} -> {index, pid} end)
    |> Enum.sort()
  end

  @doc """
  Waits for every worker's boot and checks the partitions. `{:ok, infos}` gives each
  worker's boot info by index; otherwise the first infrastructure error.
  """
  @spec await(Supervisor.supervisor(), timeout()) ::
          {:ok, %{pos_integer() => map()}} | {:error, Error.t()}
  def await(pool, timeout \\ :infinity) do
    workers = workers(pool)

    workers
    |> Task.async_stream(fn {index, pid} -> {index, Worker.ready(pid, timeout)} end,
      timeout: :infinity,
      ordered: true
    )
    |> Enum.map(fn {:ok, result} -> result end)
    |> collect_infos()
    |> case do
      {:ok, infos} -> check_partitions(infos, expected_env(pool, workers))
      error -> error
    end
  end

  defp collect_infos(results) do
    Enum.reduce_while(results, {:ok, %{}}, fn
      {index, {:ok, info}}, {:ok, infos} -> {:cont, {:ok, Map.put(infos, index, info)}}
      {_index, {:error, error}}, _acc -> {:halt, {:error, error}}
    end)
  end

  defp expected_env(_pool, workers) do
    Map.new(workers, fn {index, pid} -> {index, Worker.stats(pid).env} end)
  end

  @doc """
  `{:ok, infos}` when every worker saw the environment it was given (`expected`, by
  index) and no database is used by two workers; otherwise an infrastructure error
  naming the workers.
  """
  @spec check_partitions(%{pos_integer() => map()}, %{pos_integer() => [{String.t(), String.t()}]}) ::
          {:ok, map()} | {:error, Error.t()}
  def check_partitions(infos, expected) do
    with :ok <- check_env(infos, expected),
         :ok <- check_databases(infos) do
      {:ok, infos}
    end
  end

  defp check_env(infos, expected) do
    wrong =
      for {index, info} <- Enum.sort(infos),
          {name, value} <- Map.get(expected, index, []),
          Map.get(info.env, name) != value,
          do: {index, name}

    if wrong == [],
      do: :ok,
      else: partition_error("workers did not get their environment: #{inspect(wrong)}", wrong)
  end

  defp check_databases(infos) do
    shared =
      infos
      |> Enum.flat_map(fn {index, info} -> Enum.map(info.databases, &{&1, index}) end)
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Enum.filter(fn {_database, indexes} -> length(indexes) > 1 end)
      |> Enum.sort()

    if shared == [],
      do: :ok,
      else:
        partition_error(
          "workers share a database (make the repo's database name read the partition, " <>
            "such as MIX_TEST_PARTITION): #{inspect(shared)}",
          shared
        )
  end

  defp partition_error(message, detail) do
    {:error,
     Error.infrastructure(message, %{
       category: "pool",
       retry: false,
       phase: "pool",
       partitions: inspect(detail)
     })}
  end
end
