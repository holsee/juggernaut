defmodule Juggernaut.Config.Schema do
  alias Juggernaut.Operators.Catalog

  @secrets_pattern "(API_KEY|API-KEY|TOKEN|SECRET|PASSWORD|PASSWD|CREDENTIAL|PRIVATE_KEY|ANTHROPIC|OPENAI|XAI_|AWS_)"

  @schema NimbleOptions.new!(
            paths: [
              type: {:custom, __MODULE__, :non_empty_strings, []},
              default: ["lib"],
              doc: "Source roots to mutate (`.ex` files). Each must exist."
            ],
            exclude: [type: {:list, :string}, default: [], doc: "File globs never mutated."],
            plan_limit: [
              type: {:or, [:pos_integer, {:in, [:none]}]},
              default: 5_000,
              doc:
                "The most mutants a run plans without `--size-ok`; `:none` sets no limit " <>
                  "(`Juggernaut.Plan.Size`)."
            ],
            test_paths: [
              type: {:or, [{:in, [:project]}, {:list, :string}]},
              default: :project,
              doc: "Where the tests are; `:project` uses the Mix project's `:test_paths`."
            ],
            core: [
              type: {:list, {:or, [:string, :atom]}},
              default: [],
              doc: "File globs or module patterns held to `thresholds.core`."
            ],
            unmatched_core: [
              type: {:in, [:error, :warn]},
              default: :error,
              doc:
                "A `core` pattern that names no source file under `paths` (less `exclude`): " <>
                  "`:error` stops every run with exit 2; `:warn` only warns, and the code " <>
                  "it means is held to `thresholds.changed`. `--core` refuses one either way."
            ],
            thresholds: [
              type: :keyword_list,
              default: [],
              doc: "Score thresholds.",
              keys: [
                core: [type: {:in, 0..100}, default: 100, doc: "Minimum score of core mutants."],
                changed: [type: {:in, 0..100}, default: 80, doc: "Minimum score elsewhere."],
                per: [
                  type: {:in, [:file, :run]},
                  default: :file,
                  doc: "Apply `changed` to each non-core file, or to the whole run."
                ]
              ]
            ],
            no_coverage: [
              type: {:in, [:count, :fail]},
              default: :count,
              doc: "`:count` scores NoCoverage as not killed; `:fail` also fails the gate."
            ],
            timeouts: [
              type: {:in, [:killed, :survived]},
              default: :killed,
              doc: "How a `timeout` kill is scored."
            ],
            unproven: [
              type: {:in, [:fail, :warn]},
              default: :fail,
              doc:
                "`:fail` fails the gate for each core file with a mutant the build left " <>
                  "unproven (not decided); `:warn` only counts and warns, as before 0.6.0."
            ],
            base: [
              type: :string,
              default: "main",
              doc: "Git ref the changed scope is measured against. `JUGGERNAUT_BASE` overrides."
            ],
            require_index: [
              type: :boolean,
              default: false,
              doc:
                "A changed test file that existed at the base and of which no `--full` run " <>
                  "probed any content but the current one is a usage error, not followed " <>
                  "by name, in the changed scope; a test added since is followed by name " <>
                  "and warned of."
            ],
            workers: [
              type: {:or, [{:in, [:auto]}, :pos_integer]},
              default: :auto,
              doc: "Pool size; `:auto` is `min(8, max(1, div(schedulers, worker_schedulers)))`."
            ],
            worker_schedulers: [
              type: :pos_integer,
              default: 2,
              doc: "Schedulers (`+S`) per worker."
            ],
            spares: [
              type: :boolean,
              default: true,
              doc:
                "Keep spare worker VMs parked with the project loaded (no app started, no " <>
                  "database connection held), so a worker recycle or a boot-lane job " <>
                  "skips starting a VM and loading the project."
            ],
            operators: [
              type: {:custom, __MODULE__, :operators, []},
              default: :default,
              doc: "`:default`, `:all`, or a non-empty list of operator families and categories."
            ],
            ignore_prefixes: [
              type: {:custom, __MODULE__, :non_empty_strings, []},
              default: ["juggernaut:ignore", "mutare:ignore"],
              doc: "Comment prefixes recognised as ignore directives."
            ],
            strict_ignores: [
              type: :boolean,
              default: false,
              doc: "Ignore warnings become usage errors."
            ],
            raw_calls: [
              type: {:custom, __MODULE__, :calls, [true]},
              default: [],
              doc:
                "Calls whose arguments are never mutated: `{Mod, :fun}`, " <>
                  "`{Mod, :fun, arity}` or `{Mod, :fun, arity, [positions]}`; `Mod` may be `:*`."
            ],
            skip_calls: [
              type: {:custom, __MODULE__, :calls, [false]},
              default: [],
              doc: "Calls never mutated, with their arguments and piped upstream."
            ],
            arid_calls: [
              type: {:custom, __MODULE__, :calls, [false]},
              default: [],
              doc: "Extra calls whose arguments the inner lane skips."
            ],
            bisect: [
              type: :pos_integer,
              default: 32,
              doc:
                "Compiles per function that poison isolation may spend finding the mutants that " <>
                  "do not compile; those not proven either way when they run out are unproven."
            ],
            bisect_file: [
              type: :pos_integer,
              default: 128,
              doc:
                "The cap on those compiles for a whole file; past it, the mutants of the file " <>
                  "not yet proven are unproven."
            ],
            timeout: [
              type: :keyword_list,
              default: [],
              doc: "Per-test and per-job deadlines.",
              keys: [
                multiplier: [
                  type: {:custom, __MODULE__, :multiplier, []},
                  default: 3.0,
                  doc: "Times the recorded duration (greater than 1.0)."
                ],
                min_ms: [type: :pos_integer, default: 1_000, doc: "Lower bound in milliseconds."]
              ]
            ],
            test_lanes: [
              type: :keyword_list,
              default: [],
              doc:
                "Which tests are integration tests. A mutant runs its unit tests first and " <>
                  "its integration tests only when they all pass, so a mutant that only an " <>
                  "integration test kills is reported apart (it still counts as killed).",
              keys: [
                integration: [
                  type: :keyword_list,
                  default: [],
                  doc: "The integration lane; every other test is a unit test.",
                  keys: [
                    tags: [
                      type: {:list, :atom},
                      default: [:integration],
                      doc:
                        "A test with any of these tags set (`@tag`, `@describetag` or " <>
                          "`@moduletag`, to anything but `false` or `nil`)."
                    ],
                    paths: [
                      type: {:list, :string},
                      default: ["test/integration/**"],
                      doc: "A test in a file matching any of these globs."
                    ],
                    timeout: [
                      type: :keyword_list,
                      default: [],
                      doc:
                        "The integration tests' deadlines; a key left out takes the " <>
                          "top-level `timeout`'s value.",
                      keys: [
                        multiplier: [
                          type: {:custom, __MODULE__, :multiplier, []},
                          doc: "Times the recorded duration (greater than 1.0)."
                        ],
                        min_ms: [type: :pos_integer, doc: "Lower bound in milliseconds."]
                      ]
                    ]
                  ]
                ]
              ]
            ],
            env: [
              type: {:custom, __MODULE__, :env, []},
              default: [{"MIX_TEST_PARTITION", "${MIX_TEST_PARTITION}_jg{worker}"}],
              doc:
                "OS environment per worker as `{name, template}`; `${NAME}` is the " <>
                  "controller's value, `{worker}` the worker index or `boot`. A list replaces the " <>
                  "default, so keep its `MIX_TEST_PARTITION` entry when adding one."
            ],
            worker_setup: [
              type: {:or, [{:in, [:test_alias]}, {:list, :string}]},
              default: :test_alias,
              doc: "Mix tasks run once per worker before the app starts."
            ],
            lasting_supervisors: [
              type: {:list, :atom},
              default: [],
              doc:
                "Registered supervisors under which tests may leave state that is meant to " <>
                  "last (a pool started on first use, such as `Req.FinchSupervisor`; " <>
                  "sessions the app keeps): changes in their subtrees are not drift, but a " <>
                  "survivor found on a worker where one changed is still run again on a fresh " <>
                  "worker, as such state can spare a mutant: one reboot per such survivor."
            ],
            lasting_servers: [
              type: {:list, :atom},
              default: [],
              doc:
                "Project server modules whose state tests change but no later test reads " <>
                  "(state keyed by each test's own fresh ids, a debug ring): a change in " <>
                  "their state is not residue, so it neither recycles a probe worker nor " <>
                  "sends a survivor to a fresh one. Never list a memo or cache."
            ],
            connections: [
              type: :keyword_list,
              default: [],
              doc: "The database connection budget the pool is sized within.",
              keys: [
                budget: [
                  type: {:or, [{:in, [:none]}, :pos_integer]},
                  default: :none,
                  doc: "Connections all workers may hold together; `:none` sets no limit."
                ],
                per_worker: [
                  type: {:or, [{:in, [:auto]}, :pos_integer]},
                  default: :auto,
                  doc: "Connections one worker holds; `:auto` is twice `worker_schedulers`."
                ]
              ]
            ],
            cache: [type: :boolean, default: true, doc: "Per-mutant result cache."],
            cache_inputs: [
              type: {:or, [{:in, [:tracked, :all_tracked]}, {:list, :string}]},
              default: :tracked,
              doc:
                "Files besides the code and the tests that cached results rest on: `:tracked` " <>
                  "(every git-tracked file but the `.ex` files under `paths`, the test paths, " <>
                  "the triage file and the documentation: root `*.md`, `docs/**`, " <>
                  "`.github/**`), `:all_tracked` (the same with the documentation) or a list " <>
                  "of globs."
            ],
            cache_env: [
              type: {:custom, __MODULE__, :cache_env, []},
              default: [],
              doc:
                "Environment variables whose values join the cache key: a change to one " <>
                  "drops every cached result. Only a hash of each value is kept."
            ],
            refuse_env: [
              type: {:custom, __MODULE__, :refuse_env, []},
              default: :secrets,
              doc: "Environment variable name patterns that make a run refuse to start."
            ]
          )

  @moduledoc """
  The NimbleOptions schema of `.juggernaut.exs` (see the [configuration guide](configuration.md)).

  Every key is optional. Every nested group has `default: []`, so its own defaults fill
  in when only some of its keys are given.

  ## Options

  #{NimbleOptions.docs(@schema)}
  """

  @doc "The compiled NimbleOptions schema."
  @spec schema() :: NimbleOptions.t()
  def schema, do: @schema

  @doc "The regex source used for `refuse_env: :secrets` (case-insensitive)."
  @spec secrets_pattern() :: String.t()
  def secrets_pattern, do: @secrets_pattern

  @doc "Markdown documentation of every key."
  @spec docs() :: String.t()
  def docs, do: NimbleOptions.docs(@schema)

  @doc "Validates a keyword list, filling defaults."
  @spec validate(keyword()) :: {:ok, keyword()} | {:error, NimbleOptions.ValidationError.t()}
  def validate(opts), do: NimbleOptions.validate(opts, @schema)

  @doc false
  def non_empty_strings([_ | _] = list) do
    if Enum.all?(list, &(is_binary(&1) and &1 != "")),
      do: {:ok, list},
      else: {:error, "expected a non-empty list of strings, got: #{inspect(list)}"}
  end

  def non_empty_strings(other),
    do: {:error, "expected a non-empty list of strings, got: #{inspect(other)}"}

  @doc false
  def operators(setting) when setting in [:default, :all], do: {:ok, setting}

  def operators([]),
    do:
      {:error,
       "an empty list selects no operators, so nothing would be scored; " <>
         "use :default, :all or name at least one family or category"}

  def operators(names) when is_list(names) do
    case Enum.reject(names, &(&1 in Catalog.families() or &1 in Catalog.categories())) do
      [] ->
        {:ok, names}

      [unknown | _] ->
        {:error,
         "unknown operator #{inspect(unknown)}; valid families: " <>
           Enum.join(Catalog.families(), ", ") <>
           "; valid categories: " <> Enum.join(Catalog.categories(), ", ")}
    end
  end

  def operators(other),
    do: {:error, "expected :default, :all or a list of operator names, got: #{inspect(other)}"}

  @doc false
  def calls(list, positions?) when is_list(list) do
    case Enum.reject(list, &call?(&1, positions?)) do
      [] -> {:ok, list}
      [bad | _] -> {:error, "invalid call #{inspect(bad)}, expected #{call_shapes(positions?)}"}
    end
  end

  def calls(other, positions?),
    do: {:error, "expected a list of #{call_shapes(positions?)}, got: #{inspect(other)}"}

  # The module and function are checked through `names?/1`, so the pattern never binds
  # them by name (two names checked alike read the same swapped).
  defp call?({_mod, _fun} = call, _positions?), do: names?(call)
  defp call?({_mod, _fun, arity} = call, _positions?), do: names?(call) and arity?(arity)

  defp call?({_mod, _fun, arity, positions} = call, true),
    do: names?(call) and arity?(arity) and positions?(positions)

  defp call?(_other, _positions?), do: false

  defp names?(call), do: is_atom(elem(call, 0)) and is_atom(elem(call, 1))
  defp arity?(arity), do: is_integer(arity) and arity >= 0

  defp positions?(positions),
    do: is_list(positions) and Enum.all?(positions, &(is_integer(&1) and &1 >= 0))

  defp call_shapes(true), do: "{Mod, :fun}, {Mod, :fun, arity} or {Mod, :fun, arity, [positions]}"
  defp call_shapes(false), do: "{Mod, :fun} or {Mod, :fun, arity}"

  @doc false
  def multiplier(value) when is_number(value) and value > 1.0, do: {:ok, value}

  def multiplier(value),
    do: {:error, "expected a number greater than 1.0, got: #{inspect(value)}"}

  @doc false
  def env(list) when is_list(list) do
    if Enum.all?(list, &env_entry?/1),
      do: {:ok, list},
      else: {:error, "expected {name, template} strings, got: #{inspect(list)}"}
  end

  def env(other), do: {:error, "expected {name, template} strings, got: #{inspect(other)}"}

  defp env_entry?({name, template}), do: is_binary(name) and name != "" and is_binary(template)
  defp env_entry?(_other), do: false

  @doc false
  def cache_env(list) when is_list(list) do
    if Enum.all?(list, &env_name?/1),
      do: {:ok, list},
      else: {:error, "expected a list of environment variable names, got: #{inspect(list)}"}
  end

  def cache_env(other),
    do: {:error, "expected a list of environment variable names, got: #{inspect(other)}"}

  defp env_name?(name), do: is_binary(name) and name != "" and not String.contains?(name, "=")

  @doc false
  def refuse_env(:secrets), do: {:ok, :secrets}

  def refuse_env(list) when is_list(list) do
    case Enum.find(list, &(not valid_regex?(&1))) do
      nil -> {:ok, list}
      bad -> {:error, "invalid regex #{inspect(bad)}"}
    end
  end

  def refuse_env(other),
    do: {:error, "expected :secrets or a list of regex strings, got: #{inspect(other)}"}

  defp valid_regex?(source) when is_binary(source), do: match?({:ok, _}, Regex.compile(source))
  defp valid_regex?(_other), do: false
end
