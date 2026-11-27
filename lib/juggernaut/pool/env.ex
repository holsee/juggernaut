defmodule Juggernaut.Pool.Env do
  @moduledoc """
  What a worker's `:peer` is started with, as pure functions (`DESIGN.md` §10.5).

    * `render/3` - the configured `env` templates for one worker: `${NAME}` is the
      controller's value (empty when unset), `{worker}` the worker index, or `bootN` for
      the boot lane's slot N (`boot` for `:boot`). With notbot's
      `MIX_TEST_PARTITION=_notbot`, worker 3 gets `_notbot_jg3` and boot slot 2
      `_notbot_jgboot2`, so each `config/test.exs` names its own database;
    * `os_env/3` - the whole OS environment change: `MIX_ENV=test`, `MIX_DEPS_PATH` (the
      sandbox's dependency mirror), Mix's build-location variables unset (the sandbox has
      its own `_build`), then the rendered templates;
    * `args/2` - `erl` arguments: `+S` schedulers and a `-pa` for each code path the
      peer needs before Mix loads the project (Elixir's own applications and
      Juggernaut's ebin; Mix adds the project's paths);
    * `size/2` - the pool size within the connection budget.
  """

  alias Juggernaut.Config
  alias Juggernaut.Error

  @elixir_apps [:elixir, :mix, :ex_unit, :logger, :eex]
  @unset ~w(MIX_BUILD_PATH MIX_BUILD_ROOT MIX_EXS MIX_TARGET)

  @doc "The configured `templates` rendered for `worker`, with the controller's `env`."
  @spec render(
          [{String.t(), String.t()}],
          pos_integer() | :boot | {:boot, pos_integer()},
          %{String.t() => String.t()}
        ) :: [{String.t(), String.t()}]
  def render(templates, worker, env) do
    for {name, template} <- templates, do: {name, render_one(template, worker, env)}
  end

  defp render_one(template, worker, env) do
    template
    |> String.replace(~r/\$\{([A-Za-z_][A-Za-z0-9_]*)\}/, fn match ->
      Map.get(env, String.slice(match, 2..-2//1), "")
    end)
    |> String.replace("{worker}", worker_name(worker))
  end

  defp worker_name({:boot, slot}), do: "boot#{slot}"
  defp worker_name(worker), do: to_string(worker)

  @doc """
  The OS environment change for a worker's peer, as `:peer` takes it: charlist pairs,
  `false` to unset.
  """
  @spec os_env(Path.t(), [{String.t(), String.t()}], keyword()) :: [
          {charlist(), charlist() | false}
        ]
  def os_env(deps_path, rendered, extra \\ []) do
    base = [{"MIX_ENV", "test"}, {"MIX_DEPS_PATH", deps_path}]
    unset = for name <- @unset, do: {name, false}

    for {name, value} <- unset ++ base ++ rendered ++ extra do
      {String.to_charlist(name), if(value == false, do: false, else: String.to_charlist(value))}
    end
  end

  @doc """
  The `erl` arguments: `+S` and `-pa` for each of `paths`. `schedulers` are online;
  with `created` above them (`boot_schedulers`), `+S created:schedulers` creates that
  many, so the boot can bring them all online to compile the test files
  (`Juggernaut.Peer.Boot`) and take them offline again before any test runs.
  """
  @spec args(pos_integer(), [Path.t()], pos_integer() | nil) :: [charlist()]
  def args(schedulers, paths, created \\ nil) do
    [
      ~c"+S",
      schedulers_arg(schedulers, created)
      | Enum.flat_map(paths, &[~c"-pa", String.to_charlist(&1)])
    ]
  end

  defp schedulers_arg(online, created) when is_integer(created) and created > online,
    do: ~c"#{created}:#{online}"

  defp schedulers_arg(online, _created), do: Integer.to_charlist(online)

  @doc "The code paths a peer needs before Mix loads the project."
  @spec code_paths() :: [Path.t()]
  def code_paths do
    elixir = for app <- @elixir_apps, do: Application.app_dir(app, "ebin")
    elixir ++ [Application.app_dir(:juggernaut, "ebin")]
  end

  @doc """
  The pool size: `Juggernaut.Config.workers/2`, cut down so that every worker's
  connections fit the `connections` budget (`budget` connections in all,
  `per_worker` each; `:auto` per worker is twice `worker_schedulers`, the pool a repo
  sized from `schedulers_online` opens). A budget below one worker is a config error
  (exit 2).

  `reserve` peers' connections are kept out of the budget for peers started beside the
  pool (the server's pool keeps one for the boot lane), as long as one worker still fits;
  with no budget it changes nothing.
  """
  @spec size(Config.t(), pos_integer(), non_neg_integer()) ::
          {:ok, pos_integer()} | {:error, Error.t()}
  def size(%Config{} = config, schedulers, reserve \\ 0) do
    wanted = Config.workers(config, schedulers)
    per_worker = per_worker(config)

    case Keyword.get(config.connections, :budget, :none) do
      :none ->
        {:ok, wanted}

      budget when budget >= per_worker ->
        {:ok, min(wanted, max(div(budget, per_worker) - reserve, 1))}

      budget ->
        {:error, budget_error(budget, per_worker)}
    end
  end

  @doc "Database connections one worker is counted for."
  @spec per_worker(Config.t()) :: pos_integer()
  def per_worker(%Config{connections: connections, worker_schedulers: schedulers}) do
    case Keyword.get(connections, :per_worker, :auto) do
      :auto -> 2 * schedulers
      n -> n
    end
  end

  defp budget_error(budget, per_worker) do
    Error.config(
      "the connection budget (#{budget}) is below one worker's connections (#{per_worker})",
      %{budget: budget, per_worker: per_worker}
    )
  end
end
