defmodule Juggernaut.Config do
  @moduledoc """
  The validated configuration of one project (see the [configuration guide](configuration.md)).

  `load/2` reads `.juggernaut.exs` at the project root (it is optional), validates it,
  applies the `JUGGERNAUT_BASE` override and computes the config fingerprint. Every
  failure is a `Juggernaut.Error` of type `:config` (exit 2) naming the file.

  The fingerprint is a SHA-256 over the validated options (nested keyword lists sorted,
  so formatting and key order do not matter), Juggernaut's version, the Elixir and OTP
  versions and the contents of `mix.lock`. The `JUGGERNAUT_BASE` override, `plan_limit`
  and `bisect` are not part of it: they decide which mutants run, whether a run starts,
  or which mutants are proven to compile, not how a mutant is judged, so changing them
  keeps the cached results.

  `project` is what the Mix project at the root says (`project/1`): its `:test_paths`,
  which `test_paths: :project` means (`test_paths/1`), and its `:config_path`. It is not
  an option and not part of the fingerprint.
  """

  alias Juggernaut.Config.Loader
  alias Juggernaut.Config.Schema
  alias Juggernaut.Error

  @keys [
    :paths,
    :exclude,
    :plan_limit,
    :test_paths,
    :core,
    :thresholds,
    :no_coverage,
    :timeouts,
    :base,
    :workers,
    :worker_schedulers,
    :spares,
    :operators,
    :ignore_prefixes,
    :strict_ignores,
    :raw_calls,
    :skip_calls,
    :arid_calls,
    :bisect,
    :timeout,
    :test_lanes,
    :env,
    :worker_setup,
    :lasting_supervisors,
    :lasting_servers,
    :connections,
    :cache,
    :cache_inputs,
    :refuse_env
  ]

  @project %{test_paths: ["test"], config_path: "config/config.exs"}

  @enforce_keys [:root, :fingerprint | @keys]
  defstruct [:root, :file, :fingerprint, project: @project] ++ @keys

  @type call ::
          {module() | :*, atom()}
          | {module() | :*, atom(), arity()}
          | {module() | :*, atom(), arity(), [non_neg_integer()]}

  @type t :: %__MODULE__{
          root: Path.t(),
          file: Path.t() | nil,
          fingerprint: String.t(),
          project: %{test_paths: [String.t()], config_path: String.t()},
          paths: [String.t()],
          exclude: [String.t()],
          plan_limit: pos_integer() | :none,
          test_paths: :project | [String.t()],
          core: [String.t() | module()],
          thresholds: [core: 0..100, changed: 0..100, per: :file | :run],
          no_coverage: :count | :fail,
          timeouts: :killed | :survived,
          base: String.t(),
          workers: :auto | pos_integer(),
          worker_schedulers: pos_integer(),
          spares: boolean(),
          operators: :default | :all | [atom()],
          ignore_prefixes: [String.t()],
          strict_ignores: boolean(),
          raw_calls: [call()],
          skip_calls: [call()],
          arid_calls: [call()],
          bisect: pos_integer(),
          timeout: [multiplier: number(), min_ms: pos_integer()],
          test_lanes: [
            integration: [
              tags: [atom()],
              paths: [String.t()],
              timeout: [multiplier: number(), min_ms: pos_integer()]
            ]
          ],
          env: [{String.t(), String.t()}],
          worker_setup: :test_alias | [String.t()],
          lasting_supervisors: [atom()],
          lasting_servers: [module()],
          connections: [budget: :none | pos_integer(), per_worker: :auto | pos_integer()],
          cache: boolean(),
          cache_inputs: :tracked | :all_tracked | [String.t()],
          refuse_env: :secrets | [String.t()]
        }

  @doc "The option keys of `.juggernaut.exs`, in documentation order."
  @spec keys() :: [atom()]
  def keys, do: @keys

  @doc """
  Loads the configuration of the project at `root`. `env` supplies `JUGGERNAUT_BASE`.
  """
  @spec load(Path.t(), %{String.t() => String.t()}) :: {:ok, t()} | {:error, Error.t()}
  def load(root, env \\ System.get_env()) do
    with {:ok, opts, file} <- Loader.load(root),
         :ok <- check_paths(root, opts[:paths]) do
      config =
        struct!(__MODULE__, [
          {:root, root},
          {:file, file},
          {:project, project(root)},
          {:fingerprint, fingerprint(Keyword.drop(opts, [:plan_limit, :bisect]), read_lock(root))}
          | opts
        ])

      {:ok, apply_env(config, env)}
    end
  end

  @doc """
  What the Mix project at `root` sets: its `:test_paths` and `:config_path`, Mix's
  defaults for what it leaves out (`["test"]`, `"config/config.exs"`). Only the current
  Mix project can be read without loading it, so for any other root (a project Mix has
  not loaded) these are Mix's defaults.
  """
  @spec project(Path.t()) :: %{test_paths: [String.t()], config_path: String.t()}
  def project(root) do
    if Mix.Project.get() && Mix.Project.project_file() == Path.expand("mix.exs", root) do
      config = Mix.Project.config()

      %{
        test_paths: config[:test_paths] || @project.test_paths,
        config_path: config[:config_path] || @project.config_path
      }
    else
      @project
    end
  end

  @doc """
  The test paths of `config`, normalised (`./test/` is `test`):
  the `test_paths` option, or for `:project` the Mix project's (`project/1`).
  """
  @spec test_paths(t()) :: [String.t()]
  def test_paths(%__MODULE__{test_paths: :project, project: project}),
    do: Enum.map(project.test_paths, &normalise/1)

  def test_paths(%__MODULE__{test_paths: paths}), do: Enum.map(paths, &normalise/1)

  # `./test/` is `test`: the plan matches changed files to these by prefix.
  defp normalise(path), do: path |> Path.split() |> Enum.reject(&(&1 == ".")) |> Path.join()

  defp check_paths(root, paths) do
    case Enum.find(paths, &(not File.dir?(Path.join(root, &1)))) do
      nil -> :ok
      missing -> {:error, Loader.error(":paths entry #{inspect(missing)} does not exist")}
    end
  end

  defp read_lock(root) do
    case File.read(Path.join(root, "mix.lock")) do
      {:ok, contents} -> contents
      {:error, _} -> ""
    end
  end

  defp apply_env(config, env) do
    case Map.get(env, "JUGGERNAUT_BASE", "") do
      "" -> config
      base -> %{config | base: base}
    end
  end

  @doc """
  The fingerprint of validated options and the contents of `mix.lock`, with Juggernaut's
  code (`Juggernaut.code_id/0`, not its version), Elixir's and OTP's.
  """
  @spec fingerprint(keyword(), binary()) :: String.t()
  def fingerprint(opts, lock) do
    term = {canonical(opts), Juggernaut.code_id(), System.version(), System.otp_release(), lock}

    :sha256
    |> :crypto.hash(:erlang.term_to_binary(term, [:deterministic]))
    |> Base.encode16(case: :lower)
  end

  defp canonical([{key, _} | _] = list) when is_atom(key) do
    if Keyword.keyword?(list),
      do: list |> Enum.map(fn {k, v} -> {k, canonical(v)} end) |> Enum.sort(),
      else: list
  end

  defp canonical(value), do: value

  @doc """
  The pool size: `workers`, or for `:auto`
  `min(8, max(1, div(schedulers, worker_schedulers)))`.
  """
  @spec workers(t(), pos_integer()) :: pos_integer()
  def workers(%__MODULE__{workers: :auto, worker_schedulers: per}, schedulers),
    do: min(8, max(1, div(schedulers, per)))

  def workers(%__MODULE__{workers: n}, _schedulers), do: n

  @doc """
  Names of set, non-empty environment variables matching `refuse_env`, sorted. Values
  are never returned.
  """
  @spec refused_env(t(), %{String.t() => String.t()}) :: [String.t()]
  def refused_env(%__MODULE__{refuse_env: patterns}, env) do
    regexes = regexes(patterns)

    env
    |> Enum.filter(fn {name, value} ->
      value != "" and Enum.any?(regexes, &Regex.match?(&1, name))
    end)
    |> Enum.map(&elem(&1, 0))
    |> Enum.sort()
  end

  defp regexes(:secrets), do: [Regex.compile!(Schema.secrets_pattern(), "i")]
  defp regexes(sources), do: Enum.map(sources, &Regex.compile!/1)

  @doc """
  `:ok`, or a config error naming (never showing) the refused variables.
  """
  @spec check_env(t(), %{String.t() => String.t()}) :: :ok | {:error, Error.t()}
  def check_env(config, env) do
    case refused_env(config, env) do
      [] ->
        :ok

      names ->
        {:error,
         Error.config(
           "refusing to run with credential-like environment variables set: " <>
             Enum.join(names, ", ") <> " (unset them or change refuse_env)",
           %{env: names}
         )}
    end
  end
end
