defmodule Juggernaut.Store.Codec do
  @moduledoc """
  Encodes the structs of design notes §14.1 as JSON-ready maps with string keys, and
  decodes them back.

  Decoding never uses `keys: :atoms`. Enumerated values (statuses, lanes, operators, ...)
  are matched against their known lists; an unknown value fails the decode. Module and
  function names are atoms created from our own run files, which only ever name modules
  and functions of the project under test.

  `decode/2` returns `{:error, reason}` instead of raising, for a missing field, an unknown
  value or a value of the wrong type alike, so a reader can skip or rebuild what it cannot
  read (§7: never crash on old data). Every field is checked against its §14.1 type (a
  string, a non-negative or positive integer, a number, a list or map of those), so a
  decoded struct always matches the typespecs the views code against.
  """

  alias Juggernaut.Cache
  alias Juggernaut.Mutant
  alias Juggernaut.Operators.Catalog
  alias Juggernaut.Peer.Boot
  alias Juggernaut.Phase
  alias Juggernaut.Result
  alias Juggernaut.Run
  alias Juggernaut.Summary
  alias Juggernaut.TestRef

  @type kind :: :run | :mutant | :result | :test_ref | :phase | :summary

  @doc "Encodes a struct as a map with string keys. A `Run` is encoded without mutants and results."
  @spec encode(struct()) :: map()
  def encode(%Run{} = run) do
    %{
      "format" => run.format,
      "id" => run.id,
      "version" => run.version,
      "elixir" => run.elixir,
      "otp" => run.otp,
      "lane" => str(run.lane),
      "scope" => scope(run.scope),
      "started_at" => datetime(run.started_at),
      "finished_at" => datetime(run.finished_at),
      "actor" => run.actor,
      "commit" => run.commit,
      "dirty" => run.dirty?,
      "dirty_hash" => run.dirty_hash,
      "config_fingerprint" => run.config_fingerprint,
      "seed" => run.seed,
      "workers" => run.workers,
      "argv" => run.argv,
      "phases" => Enum.map(run.phases, &encode/1),
      "summary" => maybe(run.summary, &encode/1),
      "recycles" => Enum.map(run.recycles, &recycle/1),
      "boot_lane" => maybe(run.boot_lane, &boot_lane/1)
    }
  end

  def encode(%Mutant{} = m) do
    %{
      "id" => m.id,
      "key" => m.key,
      "switch" => m.switch,
      "file" => m.file,
      "module" => str(m.module),
      "function" => function(m.function),
      "clause" => m.clause,
      "path" => m.path,
      "operator" => str(m.operator),
      "variant" => m.variant,
      "category" => str(m.category),
      "position" => str(m.position),
      "location" => location(m.location),
      "original" => m.original,
      "replacement" => m.replacement,
      "diff" => m.diff,
      "core" => m.core?,
      "ignore" => maybe(m.ignore, &ignore/1)
    }
  end

  def encode(%Result{} = r) do
    %{
      "mutant_id" => r.mutant_id,
      "status" => str(r.status),
      "kill_kind" => str(r.kill_kind),
      "test_lane" => str(r.test_lane),
      "selection" => str(r.selection),
      "tests" => Enum.map(r.tests, &encode/1),
      "killed_by" => maybe(r.killed_by, &encode/1),
      "nearest_miss" => maybe(r.nearest_miss, &nearest_miss/1),
      "duration_ms" => r.duration_ms,
      "worker" => worker(r.worker),
      "reused_from" => r.reused_from,
      "control" => str(r.control),
      "reason" => r.reason,
      "control_failure" => r.control_failure,
      "boots" => Enum.map(r.boots, &boot_clocks/1),
      "signals" => r.signals,
      "origin" => str(r.origin)
    }
    |> then(&if(r.verified, do: Map.put(&1, "verified", true), else: &1))
  end

  def encode(%TestRef{} = t) do
    %{
      "id" => t.id,
      "module" => str(t.module),
      "name" => str(t.name),
      "file" => t.file,
      "line" => t.line,
      "duration_ms" => t.duration_ms,
      "outcome" => str(t.outcome)
    }
  end

  def encode(%Phase{} = p) do
    %{"name" => str(p.name), "started_ms" => p.started_ms, "duration_ms" => p.duration_ms}
  end

  def encode(%Summary{} = s) do
    %{
      "verdict" => str(s.verdict),
      "exit_code" => s.exit_code,
      "advisory" => s.advisory?,
      "counts" => string_keys(s.counts),
      "kill_kinds" => string_keys(s.kill_kinds),
      "score" => %{"run" => s.score.run, "core" => s.score.core, "files" => s.score.files},
      "failures" => Enum.map(s.failures, &failure/1),
      "new_ignores" => s.new_ignores,
      "new_ignores_since" => s.new_ignores_since,
      "triage_claims" => s.triage_claims,
      "weakening" => s.weakening,
      "reused" => reused(s.reused),
      "cache_written" => written(s.cache_written),
      "wall_ms" => s.wall_ms,
      "timeouts" => str(s.timeouts),
      "error" => s.error,
      "signal_deaths" => s.signal_deaths
    }
  end

  @doc "Decodes a map written by `encode/1` into the struct of `kind`."
  @spec decode(kind(), map()) :: {:ok, struct()} | {:error, String.t()}
  def decode(kind, map) when is_map(map) do
    {:ok, decode!(kind, map)}
  rescue
    # `decode!/2` only reads the map it is given, so any exception means the data is not a
    # record of `kind`: a missing key, an unknown value, or a value of the wrong type (a
    # string where an object or a list belongs raises BadMapError, Protocol.UndefinedError
    # and others). Each becomes an error, never a crash (§7).
    e -> {:error, "cannot decode #{kind}: #{Exception.message(e)}"}
  end

  def decode(kind, other), do: {:error, "cannot decode #{kind}: not an object: #{inspect(other)}"}

  defp decode!(:run, m) do
    %Run{
      format: req(m, "format", :positive),
      id: req(m, "id", :string),
      version: opt(m, "version", :string),
      elixir: opt(m, "elixir", :string),
      otp: opt(m, "otp", :string),
      lane: atom!(fetch!(m, "lane"), Run.lanes()),
      scope: scope!(fetch!(m, "scope")),
      started_at: datetime!(req(m, "started_at", :string)),
      finished_at: datetime!(m["finished_at"]),
      actor: opt(m, "actor", :string),
      commit: opt(m, "commit", :string),
      dirty?: m["dirty"] == true,
      dirty_hash: opt(m, "dirty_hash", :string),
      config_fingerprint: opt(m, "config_fingerprint", :string),
      seed: opt(m, "seed", :count),
      workers: opt(m, "workers", :positive),
      argv: get(m, "argv", [], :strings),
      phases: Enum.map(list(m, "phases"), &decode!(:phase, &1)),
      summary: maybe(m["summary"], &decode!(:summary, &1)),
      recycles: Enum.map(list(m, "recycles"), &recycle!/1),
      boot_lane: maybe(m["boot_lane"], &boot_lane!/1)
    }
  end

  defp decode!(:mutant, m) do
    %Mutant{
      id: req(m, "id", :string),
      key: req(m, "key", :string),
      switch: opt(m, "switch", :positive),
      file: opt(m, "file", :string),
      module: module!(m["module"]),
      function: function!(m["function"]),
      clause: opt(m, "clause", :count),
      path: get(m, "path", [], :counts),
      operator: atom!(m["operator"], Catalog.families()),
      variant: opt(m, "variant", :string),
      category: atom!(m["category"], Catalog.categories()),
      position: atom!(fetch!(m, "position"), Mutant.positions()),
      location: location!(m["location"]),
      original: get(m, "original", "", :string),
      replacement: get(m, "replacement", "", :string),
      diff: get(m, "diff", "", :string),
      core?: m["core"] == true,
      ignore: maybe(m["ignore"], &ignore!/1)
    }
  end

  defp decode!(:result, m) do
    result = %Result{
      mutant_id: req(m, "mutant_id", :string),
      status: atom!(fetch!(m, "status"), Result.statuses()),
      kill_kind: atom!(m["kill_kind"], Result.kill_kinds()),
      test_lane: atom!(m["test_lane"], Result.test_lanes()),
      selection: atom!(fetch!(m, "selection"), Result.selections()),
      tests: Enum.map(list(m, "tests"), &decode!(:test_ref, &1)),
      killed_by: maybe(m["killed_by"], &decode!(:test_ref, &1)),
      nearest_miss: maybe(m["nearest_miss"], &nearest_miss!/1),
      duration_ms: get(m, "duration_ms", 0, :count),
      worker: worker!(m["worker"]),
      reused_from: opt(m, "reused_from", :string),
      control: atom!(m["control"], Result.controls()),
      reason: opt(m, "reason", :string),
      control_failure: opt(m, "control_failure", :map),
      boots: Enum.map(list(m, "boots"), &boot_clocks!/1),
      signals: get(m, "signals", [], :strings),
      verified: m["verified"] == true
    }

    %{result | origin: origin!(m, result)}
  end

  defp decode!(:test_ref, m) do
    %TestRef{
      id: req(m, "id", :string),
      module: module!(fetch!(m, "module")),
      name: String.to_atom(req(m, "name", :string)),
      file: req(m, "file", :string),
      line: req(m, "line", :positive),
      duration_ms: opt(m, "duration_ms", :count),
      outcome: atom!(m["outcome"], TestRef.outcomes())
    }
  end

  defp decode!(:phase, m) do
    %Phase{
      name: atom!(fetch!(m, "name"), Phase.names()),
      started_ms: req(m, "started_ms", :count),
      duration_ms: req(m, "duration_ms", :count)
    }
  end

  defp decode!(:summary, m) do
    score = get(m, "score", %{}, :map)
    reused = get(m, "reused", %{}, :map)

    %Summary{
      verdict: atom!(fetch!(m, "verdict"), Summary.verdicts()),
      exit_code: req(m, "exit_code", :exit_code),
      advisory?: m["advisory"] == true,
      counts: known_keys(get(m, "counts", %{}, :count_map), Summary.count_keys()),
      kill_kinds: known_keys(get(m, "kill_kinds", %{}, :count_map), Result.kill_kinds()),
      score: %{
        run: opt(score, "run", :number),
        core: opt(score, "core", :number),
        files: get(score, "files", %{}, :number_map)
      },
      failures: Enum.map(list(m, "failures"), &failure!/1),
      new_ignores: get(m, "new_ignores", [], :maps),
      new_ignores_since: opt(m, "new_ignores_since", :map),
      triage_claims: get(m, "triage_claims", [], :maps),
      weakening: get(m, "weakening", [], :maps),
      reused: reused!(reused),
      cache_written: maybe(opt(m, "cache_written", :map), &written!/1),
      wall_ms: get(m, "wall_ms", 0, :count),
      timeouts: atom!(m["timeouts"], [:killed, :survived]),
      error: opt(m, "error", :string),
      signal_deaths: get(m, "signal_deaths", %{}, :count_map)
    }
  end

  # A result recorded before 0.6.0 has no origin: an unproven one with deaths by signal was
  # left by them, one without by the build.
  defp origin!(%{"origin" => origin}, _result), do: atom!(origin, Result.origins())
  defp origin!(_m, %Result{status: :unproven, signals: [_ | _]}), do: :signal
  defp origin!(_m, %Result{status: :unproven}), do: :build
  defp origin!(_m, _result), do: nil

  defp miss(nil), do: nil

  defp miss(miss),
    do: %{
      "globals" => miss.globals,
      "mutants" => string_keys(miss.mutants),
      "unkeyed" => miss.unkeyed
    }

  defp miss!(m) do
    %{
      globals: opt(m, "globals", :string),
      mutants: known_keys(get(m, "mutants", %{}, :count_map), Cache.misses()),
      unkeyed: get(m, "unkeyed", [], :strings)
    }
  end

  # A summary made before 0.6.0, or by hand, has no `verify`: it stays without one.
  defp reused(reused) do
    encoded = %{
      "results" => reused.results,
      "recorded_ms" => reused.recorded_ms,
      "miss" => miss(Map.get(reused, :miss))
    }

    case Map.fetch(reused, :verify) do
      {:ok, counts} -> Map.put(encoded, "verify", verify(counts))
      :error -> encoded
    end
  end

  defp reused!(m) do
    decoded = %{
      results: get(m, "results", 0, :count),
      recorded_ms: get(m, "recorded_ms", 0, :count),
      miss: maybe(opt(m, "miss", :map), &miss!/1)
    }

    if Map.has_key?(m, "verify"),
      do: Map.put(decoded, :verify, maybe(opt(m, "verify", :map), &verify!/1)),
      else: decoded
  end

  @verify_keys [:verified, :remeasured, :failed, :errors]

  defp verify(nil), do: nil
  defp verify(counts), do: string_keys(counts)

  defp verify!(m), do: Map.new(@verify_keys, &{&1, get(m, Atom.to_string(&1), 0, :count)})

  defp written(nil), do: nil

  defp written(w),
    do: %{"written" => w.written, "entries" => w.entries, "reason" => w.reason}

  defp written!(m) do
    %{
      written: get(m, "written", false, :boolean),
      entries: get(m, "entries", 0, :count),
      reason: opt(m, "reason", :string)
    }
  end

  # -- helpers ------------------------------------------------------------------

  defp str(nil), do: nil
  defp str(atom) when is_atom(atom), do: Atom.to_string(atom)

  defp fetch!(map, key), do: Map.fetch!(map, key)

  # A required field of `type`.
  defp req(map, key, type), do: check!(fetch!(map, key), key, type)

  # An optional field of `type`: nil when absent or null.
  defp opt(map, key, type), do: get(map, key, nil, type)

  # A field of `type`, or `default` when absent or null.
  defp get(map, key, default, type) do
    case Map.get(map, key) do
      nil -> default
      value -> check!(value, key, type)
    end
  end

  defp list(map, key), do: get(map, key, [], :list)

  # `value` when it is of `type`; otherwise raises, naming the field.
  defp check!(value, key, type) do
    if valid?(type, value),
      do: value,
      else: raise(ArgumentError, "#{key}: expected #{type}, got: #{inspect(value)}")
  end

  defp valid?(type, value), do: Map.fetch!(types(), type).(value)

  # The field types: scalars, then lists and maps of them.
  defp types do
    %{
      string: &is_binary/1,
      boolean: &is_boolean/1,
      count: &count?/1,
      positive: &(count?(&1) and &1 > 0),
      number: &is_number/1,
      exit_code: &(&1 in 0..3),
      map: &is_map/1,
      list: &is_list/1,
      strings: &all?(&1, :string),
      counts: &all?(&1, :count),
      positives: &all?(&1, :positive),
      maps: &all?(&1, :map),
      count_map: &values?(&1, :count),
      number_map: &values?(&1, :number)
    }
  end

  defp count?(v), do: is_integer(v) and v >= 0
  defp all?(v, type), do: is_list(v) and Enum.all?(v, &valid?(type, &1))
  defp values?(v, type), do: is_map(v) and all?(Map.values(v), type)

  defp maybe(nil, _fun), do: nil
  defp maybe(value, fun), do: fun.(value)

  @doc false
  # The atom in `allowed` spelled `value`; nil passes through; anything else raises.
  @spec atom!(String.t() | nil, [atom()]) :: atom() | nil
  def atom!(nil, _allowed), do: nil

  def atom!(value, allowed) when is_binary(value) do
    Enum.find(allowed, &(Atom.to_string(&1) == value)) ||
      raise ArgumentError, "unknown value #{inspect(value)}"
  end

  defp module!(nil), do: nil
  defp module!(name) when is_binary(name), do: String.to_atom(name)

  defp string_keys(map), do: Map.new(map, fn {k, v} -> {to_string(k), v} end)

  # Known keys become atoms; keys from a newer writer are kept as strings.
  defp known_keys(map, known) do
    Map.new(map, fn {k, v} -> {Enum.find(known, k, &(Atom.to_string(&1) == k)), v} end)
  end

  defp datetime(nil), do: nil
  defp datetime(%DateTime{} = dt), do: DateTime.to_iso8601(dt)

  defp datetime!(nil), do: nil

  defp datetime!(value) do
    {:ok, dt, 0} = DateTime.from_iso8601(value)
    dt
  end

  defp function(nil), do: nil
  defp function({name, arity}), do: "#{name}/#{arity}"

  defp function!(nil), do: nil

  defp function!(value) do
    [name, arity] = Regex.run(~r{\A(.+)/(\d+)\z}, value, capture: :all_but_first)
    {String.to_atom(name), String.to_integer(arity)}
  end

  defp location(nil), do: nil

  defp location(%{start: {sl, sc}, end: {el, ec}}),
    do: %{"start" => [sl, sc], "end" => [el, ec]}

  defp location!(nil), do: nil

  defp location!(%{"start" => [sl, sc] = start, "end" => [el, ec] = finish}) do
    check!(start ++ finish, "location", :positives)
    %{start: {sl, sc}, end: {el, ec}}
  end

  defp ignore(i) do
    %{
      "prefix" => i.prefix,
      "scope" => str(i.scope),
      "filter" => i.filter,
      "reason" => i.reason,
      "line" => i.line
    }
  end

  defp ignore!(m) do
    %{
      prefix: req(m, "prefix", :string),
      scope: atom!(fetch!(m, "scope"), [:line, :region, :file]),
      filter: get(m, "filter", [], :strings),
      reason: opt(m, "reason", :string),
      line: opt(m, "line", :positive)
    }
  end

  # A boot's stage clocks: stage name to ms, the stages as `Juggernaut.Peer.Boot` names them.
  defp boot_clocks(clocks), do: Map.new(clocks, fn {stage, ms} -> {Atom.to_string(stage), ms} end)

  defp boot_clocks!(m) when is_map(m) do
    Map.new(m, fn {stage, ms} ->
      {atom!(stage, Boot.stage_names()), check!(ms, stage, :count)}
    end)
  end

  defp nearest_miss(%{test: test, site_hits: hits}), do: %{"test" => test, "site_hits" => hits}

  defp nearest_miss!(m),
    do: %{test: req(m, "test", :string), site_hits: req(m, "site_hits", :positive)}

  defp worker(:boot), do: "boot"
  defp worker(other), do: other

  defp worker!("boot"), do: :boot
  defp worker!(other) when is_integer(other) or is_nil(other), do: other

  defp recycle(%{worker: w, reason: reason}), do: %{"worker" => worker(w), "reason" => reason}

  @boot_lane_counts ~w(boot_set warm_tried warm_killed warm_ms boot_lane strike_killed concurrency)a

  defp boot_lane(lane) do
    counts = for key <- @boot_lane_counts, into: %{}, do: {Atom.to_string(key), lane[key]}

    counts
    |> Map.put("reason", lane.reason)
    |> Map.put("warm", Map.new(Map.get(lane, :warm, %{}), &warm_outcome/1))
  end

  defp warm_outcome({id, %{status: status, hash: hash}}),
    do: {id, %{"status" => Atom.to_string(status), "hash" => hash}}

  # Runs recorded before warm kills became boot-lane strikes counted them as
  # `warm_settled` and ran no strike; runs before 0.2 kept no warm outcomes.
  defp boot_lane!(m) do
    m =
      m
      |> Map.put_new_lazy("warm_killed", fn -> m["warm_settled"] end)
      |> Map.put_new("strike_killed", 0)

    counts =
      for key <- @boot_lane_counts, into: %{}, do: {key, req(m, Atom.to_string(key), :count)}

    counts
    |> Map.put(:reason, req(m, "reason", :string))
    |> Map.put(:warm, warm_outcomes!(m["warm"]))
  end

  defp warm_outcomes!(nil), do: %{}

  defp warm_outcomes!(warm) when is_map(warm) do
    Map.new(warm, fn {id, outcome} ->
      {id,
       %{
         status: atom!(fetch!(outcome, "status"), [:killed, :survived]),
         hash: req(outcome, "hash", :string)
       }}
    end)
  end

  defp warm_outcomes!(other), do: raise(ArgumentError, "invalid warm outcomes: #{inspect(other)}")

  defp recycle!(m), do: %{worker: worker!(m["worker"]), reason: req(m, "reason", :string)}

  defp scope!(m) do
    %{
      kind: atom!(fetch!(m, "kind"), Run.scope_kinds()),
      ref: opt(m, "ref", :string),
      files: get(m, "files", [], :strings),
      core: get(m, "core", false, :boolean)
    }
    |> present(m, "unmatched_core", :unmatched_core, &get(&1, "unmatched_core", [], :strings))
    |> present(m, "unscored_core", :unscored_core, &get(&1, "unscored_core", [], :strings))
    |> present(m, "widened", :widened, &widened!(&1["widened"]))
    |> present(m, "followed_by_name", :followed_by_name, fn m ->
      Enum.map(list(m, "followed_by_name"), &followed!/1)
    end)
    |> present(m, "index_moved_aside", :index_moved_aside, &req(&1, "index_moved_aside", :string))
  end

  defp widened!(m), do: %{by: req(m, "by", :strings), core: req(m, "core", :boolean)}

  defp followed!(m), do: %{test: req(m, "test", :string), sources: req(m, "sources", :strings)}

  # A run's scope; `unmatched_core` only when the run found such patterns (HOL-176),
  # `unscored_core` only when some core file scored no mutant (HOL-185), `widened` only
  # when something widened its `--changed` scope (HOL-212), and `followed_by_name` only
  # when it followed changed tests by name (HOL-299); `index_moved_aside` only when it moved
  # a store holding a coverage index aside (HOL-320).
  defp scope(scope) do
    %{
      "kind" => str(scope.kind),
      "ref" => scope.ref,
      "files" => scope.files,
      "core" => Map.get(scope, :core, false)
    }
    |> present(scope, :unmatched_core, "unmatched_core", & &1.unmatched_core)
    |> present(scope, :unscored_core, "unscored_core", & &1.unscored_core)
    |> present(scope, :widened, "widened", &widened(&1.widened))
    |> present(scope, :followed_by_name, "followed_by_name", fn scope ->
      Enum.map(scope.followed_by_name, &followed/1)
    end)
    |> present(scope, :index_moved_aside, "index_moved_aside", & &1.index_moved_aside)
  end

  defp widened(w), do: %{"by" => w.by, "core" => w.core}

  defp followed(f), do: %{"test" => f.test, "sources" => f.sources}

  # `into` with `to` set to `value.(from)` when `from` has `key`, else as it is: the keys a
  # scope has only when it needs them.
  defp present(into, from, key, to, value) do
    # juggernaut:ignore[map_keyword] `into` never has `to` yet
    if Map.has_key?(from, key), do: Map.put(into, to, value.(from)), else: into
  end

  defp failure(f) do
    %{
      "rule" => str(f.rule),
      "file" => f.file,
      "mutant_id" => f.mutant_id,
      "score" => f.score,
      "threshold" => f.threshold
    }
  end

  defp failure!(m) do
    %{
      rule: atom!(fetch!(m, "rule"), Summary.rules()),
      file: opt(m, "file", :string),
      mutant_id: opt(m, "mutant_id", :string),
      score: opt(m, "score", :number),
      threshold: opt(m, "threshold", :number)
    }
  end
end
