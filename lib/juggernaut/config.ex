defmodule Juggernaut.Config do
  @moduledoc """
  The validated configuration of one project (see the [configuration guide](configuration.md)).

  `load/2` reads `.juggernaut.exs` at the project root (it is optional), validates it,
  applies the `JUGGERNAUT_BASE` override and computes the config fingerprint. Every
  failure is a `Juggernaut.Error` of type `:config` (exit 2) naming the file.

  The fingerprint is a SHA-256 over the validated options (nested keyword lists sorted,
  so formatting and key order do not matter), Juggernaut's version, the Elixir and OTP
  versions and the contents of `mix.lock`. The `JUGGERNAUT_BASE` override, `plan_limit`,
  `unmatched_core`, `require_index`, `bisect`, `bisect_file` and `unproven` are not part of
  it: they decide which mutants run, whether a run starts, which mutants are proven to
  compile, or whether unproven mutants fail the gate, not how a mutant is judged. That keeps
  the cached results only for `JUGGERNAUT_BASE`: `.juggernaut.exs` is itself a cache input
  (`cache_inputs`) when git tracks it, so editing it, for any key, drops every cached result.

  `deprecated_prefixes` is not an option: the ignore prefixes honoured only because the
  default `ignore_prefixes` lists them (`mutare:ignore`, HOL-217), `[]` when the file sets
  `ignore_prefixes`.

  `project` is what the Mix project at the root says (`project/1`): its `:test_paths`,
  which `test_paths: :project` means (`test_paths/1`), and its `:config_path`. It is not
  an option and not part of the fingerprint.
  """

  alias Juggernaut.Config.Loader
  alias Juggernaut.Config.Schema
  alias Juggernaut.Error
  alias Juggernaut.Operators.Catalog

  @keys [
    :paths,
    :exclude,
    :plan_limit,
    :test_paths,
    :core,
    :unmatched_core,
    :thresholds,
    :no_coverage,
    :timeouts,
    :unproven,
    :base,
    :require_index,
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
    :bisect_file,
    :timeout,
    :test_lanes,
    :env,
    :worker_setup,
    :lasting_supervisors,
    :lasting_servers,
    :connections,
    :cache,
    :cache_inputs,
    :cache_env,
    :refuse_env
  ]

  # HOL-217: the ignore prefixes honoured only because the default lists them, and which
  # a later major version drops from it.
  @deprecated_prefixes ["mutare:ignore"]

  @project %{test_paths: ["test"], config_path: "config/config.exs"}

  @enforce_keys [:root, :fingerprint | @keys]
  defstruct [:root, :file, :fingerprint, deprecated_prefixes: [], project: @project] ++ @keys

  @type call ::
          {module() | :*, atom()}
          | {module() | :*, atom(), arity()}
          | {module() | :*, atom(), arity(), [non_neg_integer()]}

  @type t :: %__MODULE__{
          root: Path.t(),
          file: Path.t() | nil,
          fingerprint: String.t(),
          deprecated_prefixes: [String.t()],
          project: %{test_paths: [String.t()], config_path: String.t()},
          paths: [String.t()],
          exclude: [String.t()],
          plan_limit: pos_integer() | :none,
          test_paths: :project | [String.t()],
          core: [String.t() | module()],
          unmatched_core: :error | :warn,
          thresholds: [core: 0..100, changed: 0..100, per: :file | :run],
          no_coverage: :count | :fail,
          timeouts: :killed | :survived,
          unproven: :fail | :warn,
          base: String.t(),
          require_index: boolean(),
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
          bisect_file: pos_integer(),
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
          cache_env: [String.t()],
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
    with {:ok, opts, file, given} <- Loader.load(root),
         :ok <- check_paths(root, opts[:paths], :paths in given) do
      config =
        struct!(__MODULE__, [
          {:root, root},
          {:file, file},
          {:deprecated_prefixes, deprecated_prefixes(given)},
          {:project, project(root)},
          {:fingerprint,
           fingerprint(
             Keyword.drop(opts, [
               :plan_limit,
               :bisect,
               :bisect_file,
               :unproven,
               :unmatched_core,
               :require_index
             ]),
             read_lock(root)
           )}
          | opts
        ])

      {:ok, apply_env(config, env)}
    end
  end

  # A file that sets ignore_prefixes keeps what it lists, whatever a later default drops.
  defp deprecated_prefixes(given),
    do: if(:ignore_prefixes in given, do: [], else: @deprecated_prefixes)

  @doc """
  What the Mix project at `root` sets: its `:test_paths` and `:config_path`, Mix's
  defaults for what it leaves out (`["test"]`, `"config/config.exs"`). Only the current
  Mix project can be read without loading it, so for any other root (a project Mix has
  not loaded) these are Mix's defaults.
  """
  @spec project(Path.t()) :: %{test_paths: [String.t()], config_path: String.t()}
  def project(root) do
    if current_project?(root) do
      config = Mix.Project.config()

      %{
        test_paths: config[:test_paths] || @project.test_paths,
        config_path: config[:config_path] || @project.config_path
      }
    else
      @project
    end
  end

  defp current_project?(root),
    do: Mix.Project.get() && Mix.Project.project_file() == Path.expand("mix.exs", root)

  defp umbrella?(root), do: current_project?(root) && Mix.Project.umbrella?()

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

  # The error names where the paths came from: .juggernaut.exs, or the default.
  defp check_paths(root, paths, given?) do
    case Enum.find(paths, &(not File.dir?(Path.join(root, &1)))) do
      nil -> :ok
      missing when given? -> {:error, Loader.error(missing_path(missing, umbrella?(root)))}
      missing -> {:error, Error.config("the default " <> missing_path(missing, umbrella?(root)))}
    end
  end

  # An umbrella root has no lib/ of its own, the default `paths` (HOL-594).
  defp missing_path(missing, true) do
    ":paths entry #{inspect(missing)} does not exist, and this is an umbrella root (its " <>
      "mix.exs sets apps_path). Umbrella projects are not supported, but plain apps can run " <>
      "from here: name their code in paths in .juggernaut.exs (paths: [\"apps/my_app/lib\"]) " <>
      "and their tests in test_paths in the root mix.exs (test_paths: [\"apps/my_app/test\"])"
  end

  defp missing_path(missing, _umbrella?), do: ":paths entry #{inspect(missing)} does not exist"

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
  code (`code_id`, by default `Juggernaut.code_id/0`, not its version), Elixir's and
  OTP's. The result cache's globals rest on it (`Juggernaut.Cache.globals/4`), so a build
  of Juggernaut whose code differs in any module drops every result an earlier build
  cached: a verdict that build scored is never replayed by one that scores differently
  (HOL-473: a timeout kill on a cold worker).
  """
  @spec fingerprint(keyword(), binary(), String.t()) :: String.t()
  def fingerprint(opts, lock, code_id \\ Juggernaut.code_id()) do
    term = {canonical(opts), code_id, System.version(), System.otp_release(), lock}

    :sha256
    |> :crypto.hash(:erlang.term_to_binary(term, [:deterministic]))
    |> Base.encode16(case: :lower)
  end

  @doc """
  What decides which mutants a whole run has (`--full`, outside the inner lane): `paths`,
  `exclude`, `operators` (by the families they name), `raw_calls`, `skip_calls`,
  `ignore_prefixes` and Juggernaut's version. The coverage index keeps it with each test a
  whole run probed, as what such a run says of a test holds for these mutants alone
  (HOL-461). The version, not `Juggernaut.code_id/0`, so that another build of one release
  keeps the index. `arid_calls` and `core` only decide what the inner lane leaves out.
  """
  @spec mutant_rules(t()) :: String.t()
  def mutant_rules(%__MODULE__{} = config) do
    rules = [
      Juggernaut.version(),
      config.paths |> Enum.map(&String.trim_trailing(&1, "/")) |> Enum.sort(),
      Enum.sort(config.exclude),
      Catalog.expand(config.operators),
      Enum.sort(config.raw_calls),
      Enum.sort(config.skip_calls),
      Enum.sort(config.ignore_prefixes)
    ]

    :sha256
    |> :crypto.hash(:erlang.term_to_binary(rules, [:deterministic]))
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
