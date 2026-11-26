defmodule Mix.Tasks.Juggernaut.Advise do
  @shortdoc "Classifies mutants and tests, suggests seams, manages warm-safe declarations"

  use Mix.Task

  alias Juggernaut.Advise
  alias Juggernaut.Advise.Tags
  alias Juggernaut.Cache.Footprint
  alias Juggernaut.CLI
  alias Juggernaut.CLI.Inputs
  alias Juggernaut.Config
  alias Juggernaut.Coverage.Index
  alias Juggernaut.Engine
  alias Juggernaut.Error
  alias Juggernaut.Store
  alias Juggernaut.Store.Layout
  alias Juggernaut.Store.Runs
  alias Juggernaut.View
  alias Juggernaut.View.Advise, as: AdviseView
  alias Juggernaut.WarmSafe
  alias Mix.Tasks.Juggernaut.Profile
  alias Mix.Tasks.Juggernaut.Triage

  @behaviour Juggernaut.CLI.Task

  @default_sample 5

  @cli [
    options: [
      format: CLI.format_option([:human, :agent]),
      integration_tag: [
        type: :string,
        keep: true,
        value: "TAG",
        doc: "A tag that declares an integration test (repeatable; default `integration`)."
      ],
      verify: [type: :boolean, doc: "Run sampled boot-set mutants both warm and on a fresh boot."],
      function: [
        type: :string,
        keep: true,
        value: "MOD.FUN/ARITY",
        doc: "With --verify, only this function's mutants (repeatable)."
      ],
      sample: [
        type: :pos_integer,
        value: "N",
        doc: "With --verify, at most N mutants per function (default #{@default_sample})."
      ],
      seed: [type: :non_neg_integer, doc: "With --verify, the sample's and ExUnit's seed."],
      warm_safe: [
        type: :string,
        value: "MOD.FUN/ARITY",
        doc: "Declare the function warm-safe (a person only; needs --reason)."
      ],
      reason: [type: :string, value: "TEXT", doc: "Why the declaration holds."],
      ack: [
        type: :string,
        value: "MOD.FUN/ARITY",
        doc: "Acknowledge a core declaration as a person (needs --as)."
      ],
      as: [type: :string, value: "NAME", doc: "Who acknowledges."],
      revoke: [type: :string, value: "MOD.FUN/ARITY", doc: "Remove the declaration."],
      declarations: [type: :boolean, doc: "List the declarations and whether each applies."]
    ],
    positional: {0, 1}
  ]

  @moduledoc """
  Advice on a recorded run, from the probe data Juggernaut already keeps.

      mix juggernaut.advise [RUN] [--format human|agent] [--integration-tag TAG]...
      mix juggernaut.advise --verify [--function MOD.FUN/ARITY]... [--sample N] [--seed N]
      mix juggernaut.advise --warm-safe MOD.FUN/ARITY --reason TEXT
      mix juggernaut.advise --ack MOD.FUN/ARITY --as NAME
      mix juggernaut.advise --revoke MOD.FUN/ARITY
      mix juggernaut.advise --declarations

  Without an action it reads the run (`RUN` is a run id, `latest~N`, or by default the
  latest scored run) and the coverage index, and reports:

    * each mutant's category: `unit` (tests that hit it in their own processes),
      `startup` (it runs while the app starts, so it needs a fresh boot), `integration`
      (it runs outside any single test, so whole files or the suite run for it),
      `uncovered`, `unscored`; and the modules with the most fallbacks;
    * each boot-set function with its warm/fresh evidence and one piece of advice:
      `declared`, `unsafe`, `declare`, `verify` or `boot_only`;
    * test files whose behaviour (`unit`, `startup`, `integration`, from what the probe
      saw them hit) differs from their declaration (the integration lane of `test_lanes`:
      its tags, or `--integration-tag`, and its paths);
    * seams: code changes that would let specific tests judge the startup-only,
      unsafe and unowned-process code;
    * the warm-safe declarations and their state.

  `--verify` samples boot-set mutants whose code tests run after boot (`--sample` per
  function, by `--seed`), runs each on a warm worker and on a fresh boot (the gate
  lane's way, declarations ignored, nothing recorded as a run) and keeps the pairs in
  `_build/juggernaut/advise/verified.json`. A gate run records the same pairs for every
  boot-set mutant it runs, so after one `--verify` is needed only for code it skipped.

  A warm-safe declaration (`.juggernaut.warm_safe.json`, committed) lets the inner and
  gate lanes settle a function's boot-set mutants on a warm worker; the release lane
  always boots them fresh. `--warm-safe` needs a reason and evidence at the function's
  current code (at least one pair, none disagreeing); it lapses when the function
  changes. On core code it changes nothing until a person runs `--ack`. Declaring and
  acknowledging are refused when `JUGGERNAUT_ACTOR` or `--as` starts with `agent`.

  ## Options

  #{Juggernaut.CLI.Options.docs(@cli)}

  ## Exit codes

    * 0 - advised, verified, declared, acknowledged, revoked or listed
    * 2 - no run, unknown function, evidence that does not allow a declaration, an
      agent declaring or acknowledging, or another usage error
    * 3 - infrastructure or harness error (`--verify`)
  """

  @impl Mix.Task
  def run(argv), do: CLI.main(__MODULE__, argv)

  @impl Juggernaut.CLI.Task
  def cli, do: @cli

  @impl Juggernaut.CLI.Task
  def execute(opts, args, ctx) do
    with {:ok, action} <- action(opts, args), do: perform(action, opts, ctx)
  end

  @doc """
  The one action asked for: `{:advise, args}`, `:verify`, `{:declare, name, reason}`,
  `{:ack, name, as}`, `{:revoke, name}` or `:declarations`.
  """
  @spec action(keyword(), [String.t()]) :: {:ok, term()} | {:error, Error.t()}
  def action(opts, args) do
    requested =
      Enum.reject(
        [
          opts[:verify] && :verify,
          opts[:warm_safe] && {:declare, opts[:warm_safe], opts[:reason]},
          opts[:ack] && {:ack, opts[:ack], opts[:as]},
          opts[:revoke] && {:revoke, opts[:revoke]},
          opts[:declarations] && :declarations
        ],
        &(&1 in [nil, false])
      )

    case requested do
      [] -> {:ok, {:advise, args}}
      [one] -> validate(one, args)
      _many -> usage("give only one of --verify, --warm-safe, --ack, --revoke or --declarations")
    end
  end

  defp validate(_action, [_ | _]), do: usage("RUN is read only without an action")

  defp validate({:declare, _name, reason}, []) do
    if String.trim(reason || "") == "",
      do: usage("--warm-safe needs --reason TEXT"),
      else: {:ok, :declare}
  end

  defp validate({:ack, _name, nil}, []), do: usage("--ack needs --as NAME")
  defp validate({:ack, _name, _as}, []), do: {:ok, :ack}
  defp validate(action, []), do: {:ok, action}

  defp perform({:advise, args}, opts, ctx), do: advise(args, opts, ctx)
  defp perform(:verify, opts, ctx), do: verify(opts, ctx)

  defp perform(:declare, opts, ctx),
    do: declare(opts[:warm_safe], String.trim(opts[:reason]), ctx)

  defp perform(:ack, opts, ctx), do: ack(opts[:ack], opts[:as], ctx)
  defp perform({:revoke, name}, _opts, ctx), do: revoke(name, ctx)
  defp perform(:declarations, _opts, ctx), do: list(ctx)

  # Advice -------------------------------------------------------------------------------

  defp advise(args, opts, ctx) do
    with {:ok, run} <- load_run(ctx, args),
         {:ok, config} <- Config.load(ctx.root, ctx.env),
         {:ok, declarations} <- WarmSafe.read(ctx.root) do
      index = Index.read(Layout.coverage_index_file(Store.root(ctx.root)))
      test_files = if index, do: Map.keys(index.files), else: []

      advice =
        Advise.analyse(run,
          index: index,
          tags: Tags.of_files(ctx.root, test_files, Engine.test_paths(config)),
          integration: integration(config, opts),
          declarations: declarations,
          pairs: pairs(run, ctx.root),
          hashes: hashes(ctx.root, files(run.mutants, declarations))
        )

      Inputs.print(AdviseView.render(opts[:format] || :human, advice))
    end
  end

  defp load_run(ctx, []), do: Runs.load_scored(Store.root(ctx.root)) |> no_run()

  defp load_run(ctx, args) do
    with {:ok, ref} <- Profile.run_ref(args), do: Inputs.load_run(ctx, ref)
  end

  defp no_run({:ok, run}), do: {:ok, run}

  defp no_run({:error, _none}),
    do: usage("there is no scored run to advise on; run mix juggernaut first")

  @default_integration [tags: [:integration], paths: ["test/integration/**"]]

  @doc """
  What declares an integration test: the `test_lanes` integration lane of `config` (its
  `tags` and `paths`; by default the tag `integration` and `test/integration/**`), with
  `--integration-tag` replacing the tags when given.
  """
  @spec integration(Config.t(), keyword()) :: %{tags: [String.t()], paths: [String.t()]}
  def integration(config, opts) do
    lane =
      Keyword.merge(
        @default_integration,
        config |> Map.get(:test_lanes) |> List.wrap() |> Keyword.get(:integration, [])
      )

    tags =
      case Keyword.get(opts, :integration_tag, []) do
        [] ->
          Enum.map(lane[:tags], &Atom.to_string/1)

        given ->
          given |> Enum.map(&(&1 |> String.trim() |> String.trim_leading(":"))) |> Enum.uniq()
      end

    %{tags: tags, paths: lane[:paths]}
  end

  defp files(mutants, %WarmSafe{entries: entries}),
    do: Enum.uniq(Enum.map(mutants, & &1.file) ++ Enum.map(entries, & &1["file"]))

  defp hashes(root, files) do
    for file <- files, {:ok, source} <- [File.read(Path.join(root, file))], into: %{} do
      {file, Footprint.file(source)}
    end
  end

  # The run's pairs and those `--verify` recorded.
  defp pairs(run, root),
    do:
      WarmSafe.merge(
        WarmSafe.pairs(run, "run " <> run.id),
        WarmSafe.read_verified(Store.root(root))
      )

  # Verify -------------------------------------------------------------------------------

  defp verify(opts, ctx) do
    seed = opts[:seed] || :rand.uniform(999_999)

    with {:ok, run} <- load_run(ctx, []),
         {:ok, functions} <- functions(opts),
         {:ok, config} <- Config.load(ctx.root, ctx.env),
         :ok <- Config.check_env(config, ctx.env),
         {:ok, ids} <- sample(run, functions, opts[:sample] || @default_sample, seed, ctx.root),
         {:ok, checked} <- Engine.check(check_request(ids, seed, config, ctx)) do
      verified(checked, opts[:format] || :human, ctx)
    end
  end

  defp functions(opts) do
    names = Keyword.get(opts, :function, [])
    keys = Enum.map(names, &WarmSafe.parse_name/1)

    case Enum.find_index(keys, &is_nil/1) do
      nil -> {:ok, keys}
      i -> usage("invalid function #{inspect(Enum.at(names, i))}: expected MOD.FUN/ARITY")
    end
  end

  @doc """
  The ids of the boot-set mutants of `run` to verify: those of `functions` (every
  function when empty) that tests reach after boot (the coverage index under `root` has
  labels for them; every one when there is no index), at most `per` per function, chosen
  by `seed`.
  """
  @spec sample(Juggernaut.Run.t(), [String.t()], pos_integer(), non_neg_integer(), Path.t()) ::
          {:ok, [String.t()]} | {:error, Error.t()}
  def sample(run, functions, per, seed, root) do
    index = Index.read(Layout.coverage_index_file(Store.root(root)))
    labels = if index, do: Index.labels(index)
    wanted = MapSet.new(functions)

    candidate? = fn mutant ->
      Advise.category(run.results[mutant.id]) == :startup and
        (functions == [] or MapSet.member?(wanted, WarmSafe.function_key(mutant))) and
        (labels == nil or Map.get(labels, mutant.key, []) != [])
    end

    ids =
      run.mutants
      |> Enum.filter(candidate?)
      |> Enum.group_by(&WarmSafe.function_key/1)
      |> Enum.sort()
      |> Enum.flat_map(fn {function, mutants} -> pick(mutants, per, {seed, function}) end)

    if ids == [],
      do: usage("no boot-set mutant that tests run after boot to verify in the latest run"),
      else: {:ok, ids}
  end

  defp pick(mutants, per, salt) do
    mutants
    |> Enum.sort_by(&:erlang.phash2({salt, &1.id}))
    |> Enum.take(per)
    |> Enum.map(& &1.id)
  end

  defp check_request(ids, seed, config, ctx) do
    print = Map.get(ctx, :progress, fn line -> IO.puts(:stderr, line) end)

    %{
      root: ctx.root,
      env: ctx.env,
      config: config,
      ids: ids,
      seed: seed,
      warm_safe: false,
      plan_opts: Map.get(ctx, :plan_opts, []),
      deps_path: Map.get_lazy(ctx, :deps_path, &Mix.Project.deps_path/0),
      worker_opts: Map.get(ctx, :worker_opts, []),
      on_event: fn
        {:phase_finished, phase} ->
          print.("phase #{phase.name} #{View.duration(phase.duration_ms)}")

        _event ->
          :ok
      end
    }
  end

  defp verified(checked, format, ctx) do
    source = "verify " <> now()
    new = WarmSafe.pairs_of(checked.mutants, checked.results, checked.boot_lane, source)
    store = Store.root(ctx.root)

    with :ok <- WarmSafe.write_verified(store, new) do
      known = WarmSafe.read_verified(store)
      hashes = hashes(ctx.root, Enum.map(checked.mutants, & &1.file))
      Inputs.print(AdviseView.verified(format, evidence_of(checked.mutants, known, hashes)))
      {:ok, if(harness?(checked), do: 3, else: 0)}
    end
  end

  defp evidence_of(mutants, pairs, hashes) do
    mutants
    |> Enum.group_by(&WarmSafe.function_key/1)
    |> Enum.sort()
    |> Enum.map(fn {function, [first | _] = ms} ->
      hash = hashes |> Map.get(first.file) |> resolve(function)
      WarmSafe.evidence(pairs, function, first.file, hash, Enum.any?(ms, & &1.core?))
    end)
  end

  defp resolve(nil, _function), do: nil
  defp resolve(hashes, function), do: Footprint.resolve(hashes, function)

  defp harness?(checked),
    do: Enum.any?(checked.results, fn {_id, r} -> r.status == :harness_error end)

  # Declarations -------------------------------------------------------------------------

  defp declare(name, reason, ctx) do
    with :ok <- person(nil, ctx.env, "declares a function warm-safe"),
         {:ok, function} <- function_key(name),
         {:ok, run} <- load_run(ctx, []),
         {:ok, evidence} <- evidence(run, function, ctx.root),
         {:ok, declarations} <- WarmSafe.read(ctx.root),
         by = Triage.actor(ctx.env),
         updated = WarmSafe.declare(declarations, evidence, reason, by, now()),
         :ok <- WarmSafe.write(ctx.root, updated) do
      info(
        "declared #{WarmSafe.name(function)} warm-safe on #{evidence.pairs} agreeing warm/fresh " <>
          "pairs: #{reason}"
      )

      if evidence.core?, do: info(ack_hint(function))
      :ok
    end
  end

  defp evidence(run, function, root) do
    case Enum.filter(run.mutants, &(WarmSafe.function_key(&1) == function)) do
      [] ->
        usage("#{WarmSafe.name(function)} has no mutants in the latest scored run")

      [first | _] = mutants ->
        hash = root |> hashes([first.file]) |> Map.get(first.file) |> resolve(function)
        core? = Enum.any?(mutants, & &1.core?)
        evidence = WarmSafe.evidence(pairs(run, root), function, first.file, hash, core?)
        if evidence.allows?, do: {:ok, evidence}, else: refused(evidence)
    end
  end

  defp refused(%{pairs: 0} = evidence),
    do:
      usage(
        "no warm/fresh pair for #{WarmSafe.name(evidence.function)} at its current code: " <>
          "run mix juggernaut.advise --verify --function #{WarmSafe.name(evidence.function)}"
      )

  defp refused(evidence),
    do:
      usage(
        "#{WarmSafe.name(evidence.function)} is not warm-safe: #{length(evidence.disagreed)} of " <>
          "#{evidence.pairs} warm/fresh pairs disagreed (" <>
          Enum.map_join(evidence.disagreed, ", ", &"#{&1.id} warm #{&1.warm}, fresh #{&1.fresh}") <>
          ")"
      )

  defp ack(name, as, ctx) do
    with :ok <- person(as, ctx.env, "acknowledges a declaration"),
         {:ok, function} <- function_key(name),
         {:ok, declarations} <- WarmSafe.read(ctx.root),
         {:ok, _entry} <- declared(declarations, function),
         :ok <- WarmSafe.write(ctx.root, WarmSafe.ack(declarations, function, as, now())) do
      info("acknowledged the warm-safe declaration on #{WarmSafe.name(function)} as #{as}")
    end
  end

  defp revoke(name, ctx) do
    with {:ok, function} <- function_key(name),
         {:ok, declarations} <- WarmSafe.read(ctx.root),
         {:ok, _entry} <- declared(declarations, function),
         :ok <- WarmSafe.write(ctx.root, WarmSafe.revoke(declarations, function)) do
      info("revoked the warm-safe declaration on #{WarmSafe.name(function)}")
    end
  end

  defp list(ctx) do
    with {:ok, %WarmSafe{entries: entries}} <- WarmSafe.read(ctx.root) do
      hashes = hashes(ctx.root, entries |> Enum.map(& &1["file"]) |> Enum.uniq())

      case entries do
        [] -> info("no warm-safe declarations")
        _ -> Enum.each(entries, &info(listing(&1, hashes)))
      end
    end
  end

  @doc "One line for a declaration: its function, its state against `hashes`, reason and who."
  @spec listing(WarmSafe.entry(), %{String.t() => Footprint.hashes()}) :: String.t()
  def listing(entry, hashes) do
    hash = hashes |> Map.get(entry["file"]) |> resolve(entry["function"])
    state = WarmSafe.state(entry, hash, false)
    ack = if WarmSafe.acked?(entry), do: ", acked by #{entry["ack"]["by"]}", else: ""

    "#{WarmSafe.name(entry["function"])}  #{state}  #{entry["reason"]}  (by #{entry["by"] || "unknown"}#{ack})"
  end

  defp declared(declarations, function) do
    case WarmSafe.find(declarations, function) do
      nil -> usage("no warm-safe declaration on #{WarmSafe.name(function)}")
      entry -> {:ok, entry}
    end
  end

  defp function_key(name) do
    case WarmSafe.parse_name(name) do
      nil -> usage("invalid function #{inspect(name)}: expected MOD.FUN/ARITY")
      key -> {:ok, key}
    end
  end

  # A person, not an agent: neither `as` nor JUGGERNAUT_ACTOR starts with `agent`.
  defp person(as, env, doing) do
    case Triage.human(as || "", env) do
      :ok -> :ok
      {:error, _agent} -> usage("only a person #{doing}; an agent never does (JUGGERNAUT_ACTOR)")
    end
  end

  defp ack_hint(function) do
    "core code: the declaration changes nothing until a person runs " <>
      "mix juggernaut.advise --ack #{WarmSafe.name(function)} --as NAME"
  end

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
  defp info(line), do: Mix.shell().info(line)
  defp usage(message), do: {:error, Error.usage(message)}
end
