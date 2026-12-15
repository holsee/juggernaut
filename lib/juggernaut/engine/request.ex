defmodule Juggernaut.Engine.Request do
  alias Juggernaut.Error

  @lanes [:inner, :gate, :release]
  @scope_kinds [:changed, :since, :files, :full]

  @optional [
    env: [type: {:map, :string, :string}, doc: "The environment (`System.get_env/0`)."],
    argv: [type: {:list, :string}, doc: "The command line, recorded with the run."],
    seed: [type: :non_neg_integer, doc: "The ExUnit seed of every job (random)."],
    workers: [type: :pos_integer, doc: "At most this many workers."],
    max_mutants: [type: :pos_integer, doc: "Run at most N mutants; the rest are pending."],
    budget_ms: [type: :non_neg_integer, doc: "No job starts after this many milliseconds."],
    fail_fast: [type: :boolean, doc: "Stop once the gate has failed (on in the inner lane)."],
    strict_ignores: [type: :boolean, doc: "Ignore warnings stop the run too."],
    plan_opts: [type: :keyword_list, doc: "Options of `Juggernaut.Plan.resolve/3`."],
    deps_path: [type: :string, doc: "The project's dependencies (`deps` under the root)."],
    path_deps: [
      type: {:list, :string},
      doc:
        "The directories of the project's path dependencies, whose files inside the " <>
          "repository the result cache rests on (none)."
    ],
    worker_opts: [type: :keyword_list, doc: "Extra `Juggernaut.Pool.Worker` options."],
    git: [type: {:fun, 2}, doc: "A git runner (`Juggernaut.Engine.Checkout.quiet/2`)."],
    on_event: [
      type: {:fun, 1},
      doc: "Called with each run event (`t:Juggernaut.View.Stream.event/0`) as it happens."
    ],
    record?: [type: :boolean, doc: "Write the run files and the history line (true)."],
    reconfirm?: [type: :boolean, doc: "Reconfirm core survivors in gate and release (true)."],
    verify?: [
      type: :boolean,
      doc:
        "Measure each kill the cache gives again by its normal job in the gate lane (true; " <>
          "false only undoes it in tests, HOL-610)."
    ],
    cache: [
      type: :boolean,
      doc: "Use the result cache as the lane allows (true; false is `--no-cache`)."
    ],
    inventory_filter: [
      type: {:fun, 1},
      doc: "Called with the inventory; returns `{:ok, inventory}` or `{:error, error}`."
    ],
    pool: [
      type: {:fun, 1},
      doc:
        "The server's warm pool: called with the request, returns `{:ok, pool, :fresh}` for a pool booted for it, `{:ok, pool, :reused}` (or `{:ok, pool}`) for one reused, which does not write the cache; never stopped."
    ],
    lock?: [type: :boolean, doc: "Take the checkout lock (true; the server holds it itself)."],
    index_moved_aside: [
      type: :string,
      doc:
        "A coverage index the warm server found in a store it moved aside as it started, " <>
          "for the run to warn of and name in its scope (HOL-320)."
    ],
    index_told: [
      type: {:fun, 0},
      doc:
        "Called once the run has warned of `:index_moved_aside`, so the server hands it to " <>
          "no later run (HOL-320)."
    ],
    warm_safe: [
      type: :boolean,
      doc:
        "Settle the boot-set mutants of warm-safe functions on a warm worker (true; never " <>
          "in the release lane; `mix juggernaut.advise --verify` turns it off)."
    ],
    force_unlock: [
      type: :boolean,
      doc: "Remove the checkout lock first, whoever holds it (`--force-unlock`; false)."
    ],
    size_ok: [
      type: :boolean,
      doc: "Run a plan larger than `plan_limit` (`--size-ok`; false)."
    ],
    fail_on_empty: [
      type: :boolean,
      doc:
        "Fail a run that measured nothing: no mutant scored, a core file planned whole " <>
          "that scored none, or a changed or since scope that compared HEAD with itself (`--fail-on-empty`; " <>
          "false)."
    ],
    harness: [
      type: :atom,
      doc:
        "The module that compiles, boots the pool and runs the jobs " <>
          "(`Juggernaut.Engine.Harness`, the default; a test gives a fake)."
    ]
  ]

  @common [
    root: [type: :string, required: true, doc: "The project root."],
    config: [
      type: {:struct, Juggernaut.Config},
      required: true,
      doc: "The loaded `.juggernaut.exs` (`Juggernaut.Config.load/2`)."
    ]
  ]

  @run_schema NimbleOptions.new!(
                @common ++
                  [
                    lane: [type: {:in, @lanes}, required: true, doc: "The lane."],
                    scope: [
                      type: {:custom, __MODULE__, :scope, []},
                      required: true,
                      doc: "`%{kind: :changed | :since | :files | :full, ref:, files:}`."
                    ]
                  ] ++ @optional
              )

  @check_schema NimbleOptions.new!(
                  @common ++
                    [
                      ids: [
                        type: {:list, :string},
                        required: true,
                        doc: "The mutant ids to check."
                      ]
                    ] ++
                    Keyword.drop(@optional, [
                      :record?,
                      :reconfirm?,
                      :verify?,
                      :inventory_filter,
                      :cache,
                      :size_ok,
                      :index_moved_aside,
                      :index_told
                    ])
                )

  @moduledoc """
  The validated request of `Juggernaut.Engine.run/1` and `Juggernaut.Engine.check/1`.

  A request is a map with atom keys. A key whose value is `nil` counts as not given, so a
  caller can pass an absent flag straight through. A missing required key, an unknown
  key or a value of the wrong type is a usage error (exit 2), never a crash.

  `check/1` takes `:ids` in place of `:lane` and `:scope`, and none of `:record?`, `:cache`,
  `:reconfirm?`, `:verify?` and `:inventory_filter`, which it sets itself. The keys of `run/1`:

  #{NimbleOptions.docs(@run_schema)}
  """

  @typedoc "A request; see the module doc for its keys."
  @type t :: %{required(atom()) => term()}

  @doc """
  Validates a request of `Juggernaut.Engine.run/1` (`:run`) or
  `Juggernaut.Engine.check/1` (`:check`). Returns the request without its `nil` values,
  or the usage error.
  """
  @spec validate(term(), :run | :check) :: {:ok, t()} | {:error, Error.t()}
  def validate(request, kind) when is_map(request) do
    given = Map.reject(request, fn {_key, value} -> is_nil(value) end)

    with :ok <- atom_keys(given),
         {:ok, valid} <- NimbleOptions.validate(given, schema(kind)) do
      {:ok, valid}
    else
      {:error, %NimbleOptions.ValidationError{} = error} ->
        {:error, Error.usage("invalid request: " <> Exception.message(error))}

      {:error, %Error{}} = error ->
        error
    end
  end

  def validate(request, _kind),
    do: {:error, Error.usage("invalid request: expected a map, got: #{inspect(request)}")}

  defp schema(:run), do: @run_schema
  defp schema(:check), do: @check_schema

  defp atom_keys(request) do
    case Enum.reject(Map.keys(request), &is_atom/1) do
      [] -> :ok
      keys -> {:error, Error.usage("invalid request: keys must be atoms, got: #{inspect(keys)}")}
    end
  end

  @doc false
  # NimbleOptions custom type of `:scope`.
  @spec scope(term()) :: {:ok, map()} | {:error, String.t()}
  # `:ref` defaults to nil, `:files` to none and `:core` to false, so every recorder can
  # read them; any other key, or a mistyped one, is refused before a mutant runs.
  def scope(%{kind: kind} = scope) when kind in @scope_kinds do
    scope = Map.merge(%{ref: nil, files: [], core: false}, scope)

    cond do
      extra = Enum.find(Map.keys(scope), &(&1 not in [:kind, :ref, :files, :core])) ->
        {:error, "unknown scope key #{inspect(extra)}; a scope has :kind, :ref, :files and :core"}

      not is_boolean(scope.core) ->
        {:error, "expected the scope's :core to be a boolean, got: #{inspect(scope.core)}"}

      not ref?(scope.ref) ->
        {:error, "expected the scope's :ref to be a string or nil, got: #{inspect(scope.ref)}"}

      not files?(scope.files) ->
        {:error,
         "expected the scope's :files to be a list of strings, got: #{inspect(scope.files)}"}

      true ->
        {:ok, scope}
    end
  end

  def scope(value),
    do:
      {:error,
       "expected a scope map with :kind in #{inspect(@scope_kinds)}, got: #{inspect(value)}"}

  defp ref?(ref), do: is_nil(ref) or is_binary(ref)
  defp files?(files), do: is_list(files) and Enum.all?(files, &is_binary/1)
end
