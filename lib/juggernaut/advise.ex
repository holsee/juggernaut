defmodule Juggernaut.Advise do
  @moduledoc """
  What `mix juggernaut.advise` says about a recorded run (`DESIGN.md` §3, §10.8), from data
  Juggernaut already keeps: the run's results (each mutant's selection), the coverage
  index (who hit each site, `Juggernaut.Coverage.Index`), the warm/fresh pairs of its
  boot set (`Juggernaut.WarmSafe.pairs/2`) and the tags the test files carry.

  Mutants, by how their tests were chosen:

    * `:unit` - tests that hit the site in their own processes (`tests`, `reconfirm`);
    * `:startup` - the site runs while the app starts or the tests load (`boot`, or
      `warm_first` when a warm-safe declaration settled it): each needs a fresh boot;
    * `:integration` - the site runs outside any single test (`suite`: a cast, a timer,
      a message, a process no test owns; `file`: `setup_all`, `on_exit`): whole files or
      the whole suite run for it;
    * `:uncovered` - no test reaches it; `:unscored` - ignored, equivalent, not compiled.

  Test files, by what the probe saw them do: `:integration` when some of their hits ran
  in processes no test owns, `:startup` when they hit sites of the boot set, `:unit`
  otherwise. A file is *declared* an integration test as the test lanes say
  (`test_lanes` in `.juggernaut.exs`): it carries one of the integration tags
  (`@moduletag`, `@describetag`, `@tag`, or a case template it `use`s), or its path
  matches one of the integration paths. A file whose behaviour and declaration differ is
  listed as misclassified. `integration_only` counts the kills that only an integration
  test made (their unit tests all passed with the mutant on).

  Each boot-set function gets one piece of advice: `:declared` (a warm-safe declaration
  applies), `:unsafe` (a warm result and a fresh one disagreed: keep booting it fresh),
  `:declare` (every pair agreed: a person may declare it warm-safe), `:verify` (no pair
  at the current code: run `--verify`) or `:boot_only` (no test runs it after boot, so it
  can never be settled warm). Seams are suggested for the startup-only and unsafe
  functions and for the code reached outside any test.
  """

  alias Juggernaut.Cache.Footprint
  alias Juggernaut.Coverage.Index
  alias Juggernaut.Coverage.Selection
  alias Juggernaut.Mutant
  alias Juggernaut.Plan.Glob
  alias Juggernaut.Result
  alias Juggernaut.Run
  alias Juggernaut.WarmSafe

  @categories [:unit, :startup, :integration, :uncovered, :unscored]

  @type category :: :unit | :startup | :integration | :uncovered | :unscored
  @type advice :: :declared | :unsafe | :declare | :verify | :boot_only
  @type t :: %{
          run_id: String.t(),
          lane: Run.lane(),
          counts: %{category() => non_neg_integer()},
          modules: [map()],
          startup: [map()],
          tests: [map()],
          misclassified: [map()],
          seams: [map()],
          declarations: [map()],
          integration_only: non_neg_integer(),
          integration: %{tags: [String.t()], paths: [String.t()]}
        }

  @doc "The categories, in report order."
  @spec categories() :: [category()]
  def categories, do: @categories

  @doc "A mutant's category from its result (see the module doc)."
  @spec category(Result.t() | nil) :: category()
  def category(%Result{selection: selection}) when selection in [:tests, :reconfirm], do: :unit
  def category(%Result{selection: selection}) when selection in [:boot, :warm_first], do: :startup
  def category(%Result{selection: selection}) when selection in [:file, :suite], do: :integration
  def category(%Result{status: :no_coverage}), do: :uncovered
  def category(_result), do: :unscored

  @doc """
  The advice on `run`. Options:

    * `:index` - the coverage index (`nil` when there is none: no test rows, no seams
      that need labels);
    * `:tags` - each test file's tags (`Juggernaut.Advise.Tags.of_files/3`);
    * `:integration` - what declares an integration test: `%{tags:, paths:}` (strings,
      path globs; none by default);
    * `:declarations` - the warm-safe declarations (`Juggernaut.WarmSafe`);
    * `:pairs` - the warm/fresh pairs known (the run's and `--verify`'s);
    * `:hashes` - each mutated file's function hashes now
      (`Juggernaut.Cache.Footprint.file/1`; a file missing is code that is gone).
  """
  @spec analyse(Run.t(), keyword()) :: t()
  def analyse(%Run{} = run, opts) do
    categorised = Enum.map(run.mutants, &{&1, category(run.results[&1.id])})
    labels = if index = opts[:index], do: Index.labels(index), else: %{}
    startup_keys = for {m, :startup} <- categorised, into: MapSet.new(), do: m.key
    startup = startup_functions(categorised, run, labels, opts)
    tests = tests(opts[:index], startup_keys, opts)

    %{
      run_id: run.id,
      lane: run.lane,
      counts: counts(categorised),
      modules: modules(categorised),
      startup: startup,
      tests: tests,
      misclassified: Enum.filter(tests, & &1.misclassified),
      seams: seams(startup, categorised, run, labels),
      declarations: declarations(opts[:declarations], run.mutants, opts[:hashes] || %{}),
      integration_only: Enum.count(run.results, fn {_id, r} -> integration_only?(r) end),
      integration: integration(opts)
    }
  end

  defp integration(opts), do: Map.merge(%{tags: [], paths: []}, opts[:integration] || %{})

  # A kill only an integration test made (`Juggernaut.Result.integration_only?/1`, where
  # two-stage test lanes are built in; none before).
  @integration_only :integration_only?

  defp integration_only?(result),
    do:
      function_exported?(Result, @integration_only, 1) and
        apply(Result, @integration_only, [result])

  defp counts(categorised) do
    base = Map.new(@categories, &{&1, 0})

    Enum.reduce(categorised, base, fn {_m, category}, acc ->
      Map.update!(acc, category, &(&1 + 1))
    end)
  end

  # Each module with its count per category, the most fallbacks (startup, integration)
  # first.
  defp modules(categorised) do
    categorised
    |> Enum.group_by(fn {m, _c} -> {inspect(m.module), m.file} end, &elem(&1, 1))
    |> Enum.map(fn {{module, file}, categories} ->
      %{
        module: module,
        file: file,
        counts: Map.merge(Map.new(@categories, &{&1, 0}), Enum.frequencies(categories))
      }
    end)
    |> Enum.sort_by(&{-(&1.counts.startup + &1.counts.integration), &1.module})
  end

  # Boot-set functions -----------------------------------------------------------------

  defp startup_functions(categorised, run, labels, opts) do
    hashes = opts[:hashes] || %{}
    pairs = opts[:pairs] || []
    declarations = opts[:declarations] || %WarmSafe{}

    categorised
    |> Enum.filter(&(elem(&1, 1) == :startup))
    |> Enum.map(&elem(&1, 0))
    |> Enum.group_by(&WarmSafe.function_key/1)
    |> Enum.map(fn {function, mutants} ->
      startup_function(function, mutants, run, labels, %{
        hashes: hashes,
        pairs: pairs,
        declarations: declarations
      })
    end)
    |> Enum.sort_by(&{-&1.mutants, &1.name})
  end

  defp startup_function(function, [first | _] = mutants, run, labels, ctx) do
    core? = Enum.any?(mutants, & &1.core?)
    hash = current_hash(ctx.hashes, first.file, function)
    evidence = WarmSafe.evidence(ctx.pairs, function, first.file, hash, core?)
    declaration = WarmSafe.find(ctx.declarations, function)
    state = declaration && WarmSafe.state(declaration, hash, core?)
    warm? = Enum.any?(mutants, &(Map.get(labels, &1.key, []) != []))

    %{
      function: function,
      name: WarmSafe.name(function),
      file: first.file,
      core?: core?,
      mutants: length(mutants),
      warm_settled:
        Enum.count(mutants, &match?(%Result{selection: :warm_first}, run.results[&1.id])),
      warm_tests?: warm?,
      evidence: evidence,
      declaration: state,
      advice: advice(state, evidence, warm?)
    }
  end

  @doc """
  The advice on a boot-set function: from its declaration's state (`nil` for none), its
  evidence (`Juggernaut.WarmSafe.evidence/5`) and whether tests run it after boot.
  """
  @spec advice(WarmSafe.state() | nil, map(), boolean()) :: advice()
  def advice(:applies, _evidence, _warm?), do: :declared
  def advice(_state, %{disagreed: [_ | _]}, _warm?), do: :unsafe
  def advice(_state, _evidence, false), do: :boot_only
  def advice(_state, %{allows?: true}, true), do: :declare
  def advice(_state, _evidence, true), do: :verify

  defp current_hash(hashes, file, function) do
    case Map.get(hashes, file) do
      nil -> nil
      file_hashes -> Footprint.resolve(file_hashes, function)
    end
  end

  # Test files ---------------------------------------------------------------------------

  defp tests(nil, _startup_keys, _opts), do: []

  defp tests(index, startup_keys, opts) do
    tags = opts[:tags] || %{}
    integration = integration(opts)

    index.files
    |> Enum.map(fn {file, record} ->
      test_file(file, record, startup_keys, Map.get(tags, file, []), integration)
    end)
    |> Enum.sort_by(&{is_nil(&1.misclassified), &1.file})
  end

  defp test_file(file, record, startup_keys, tags, integration) do
    labels = record.hits |> Map.values() |> Enum.concat()
    counts = Enum.frequencies_by(labels, &elem(&1, 0))
    startup_hits = Enum.count(Map.keys(record.hits), &MapSet.member?(startup_keys, &1))
    unowned = Map.get(counts, :none, 0)
    observed = observed(unowned, startup_hits)
    declared = declared(file, tags, integration)

    %{
      file: file,
      observed: observed,
      declared: declared,
      tags: tags,
      sites: map_size(record.hits),
      own: Map.get(counts, :test, 0),
      file_level: Map.get(counts, :file, 0),
      unowned: unowned,
      startup_hits: startup_hits,
      sources: length(record.hit_sources),
      us: record.us,
      misclassified: misclassified(declared, observed, map_size(record.hits))
    }
  end

  @doc """
  The lane a test file is declared in: `:integration` when it carries one of the
  integration `tags` or its path matches one of the `paths` globs, else `:unit`.
  """
  @spec declared(String.t(), [atom()], %{tags: [String.t()], paths: [String.t()]}) ::
          :unit | :integration
  def declared(file, tags, integration) do
    tagged? = Enum.any?(tags, &(Atom.to_string(&1) in integration.tags))
    placed? = Enum.any?(integration.paths, &Glob.match?(&1, file))
    if tagged? or placed?, do: :integration, else: :unit
  end

  defp observed(unowned, _startup) when unowned > 0, do: :integration
  defp observed(0, startup) when startup > 0, do: :startup
  defp observed(0, 0), do: :unit

  @doc """
  Why a test file declared `declared` that behaves as `observed` (hitting `sites` sites)
  is misclassified, or `nil` when it is not.
  """
  @spec misclassified(:unit | :integration, category(), non_neg_integer()) :: String.t() | nil
  def misclassified(:unit, :integration, _sites),
    do:
      "it runs code in processes no test owns (casts, timers, messages), so it behaves as an " <>
        "integration test: tag it as one, or make the code it reaches answer the test itself"

  def misclassified(:integration, :unit, sites) when sites > 0,
    do:
      "every site it reaches runs in its own tests' processes: it could run with the unit " <>
        "tests"

  def misclassified(_declared, _observed, _sites), do: nil

  # Seams ------------------------------------------------------------------------------

  defp seams(startup, categorised, run, labels) do
    startup_seams(startup) ++
      grouped_seams(categorised, run, labels, :suite) ++
      grouped_seams(categorised, run, labels, :file)
  end

  # A process start (`init`, `start_link`, ...) that only the app runs.
  @process_starts ~w(init start_link start child_spec)

  defp startup_seams(startup) do
    for %{advice: advice} = function <- startup, advice in [:boot_only, :unsafe] do
      %{
        kind: if(advice == :boot_only, do: :startup_only, else: :boot_state),
        subject: function.name,
        file: function.file,
        mutants: function.mutants,
        why: startup_why(advice, function.mutants),
        suggestion: startup_suggestion(advice, process_start?(function.function))
      }
    end
  end

  defp process_start?(function) do
    [_module, fun] = String.split(function, "|", parts: 2)
    hd(String.split(fun, "/")) in @process_starts
  end

  defp startup_why(:boot_only, n),
    do: "only the app start runs it, so each of its #{n} mutants needs a fresh boot"

  defp startup_why(:unsafe, n),
    do:
      "its tests compare what boot kept with a fresh call, so a warm worker cannot judge its " <>
        "#{n} mutants and each needs a fresh boot"

  @doc """
  The seam suggested for a boot-set function given its `advice` (`:boot_only` or
  `:unsafe`) and whether it is a process start (`init`, `start_link`, ...).
  """
  @spec startup_suggestion(:boot_only | :unsafe, boolean()) :: String.t()
  def startup_suggestion(:boot_only, true),
    do:
      "let the tests start an instance of their own (start_supervised! with a name or " <>
        "options they pass), so its start code also runs after boot, in a test"

  def startup_suggestion(:boot_only, false),
    do:
      "move the work into a function that takes its inputs (the config, the environment) " <>
        "and returns the value; call it from the app start and test it directly"

  def startup_suggestion(:unsafe, _process_start?),
    do:
      "pass the value in (an argument or option defaulting to what boot computed) or compute " <>
        "it where it is used, so tests do not depend on what boot kept"

  # Mutants whose code runs outside any single test (`:suite`: a process no test owns;
  # `:file`: setup_all, on_exit), one seam per module with every cause seen.
  defp grouped_seams(categorised, run, labels, selection) do
    for {m, :integration} <- categorised,
        %Result{selection: ^selection} <- [run.results[m.id]],
        causes = causes(selection, Map.get(labels, m.key, [])),
        causes != [] do
      {{inspect(m.module), m.file}, causes}
    end
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.map(fn {{module, file}, causes} ->
      seam(
        selection,
        module,
        file,
        length(causes),
        causes |> Enum.concat() |> Enum.uniq() |> Enum.sort()
      )
    end)
    |> Enum.sort_by(&{-&1.mutants, &1.subject})
  end

  defp causes(:suite, labels), do: for({:none, reason} <- labels, uniq: true, do: reason)
  defp causes(:file, labels), do: for({:file, file} <- labels, uniq: true, do: file)

  defp seam(:suite, module, file, n, reasons) do
    %{
      kind: :unowned_process,
      subject: module,
      file: file,
      mutants: n,
      why:
        "#{n} #{plural(n, "mutant runs", "mutants run")} outside any test (" <>
          Enum.map_join(reasons, "; ", &Selection.describe/1) <> "), so every test runs for each",
      suggestion:
        "decide in a pure function called in the caller's process and send the server the " <>
          "result, or have the process keep the caller's $callers (as Task does) so its work " <>
          "belongs to the test that asked"
    }
  end

  defp seam(:file, module, file, n, files) do
    %{
      kind: :file_level,
      subject: module,
      file: file,
      mutants: n,
      why:
        "#{n} #{plural(n, "mutant runs", "mutants run")} in setup_all, on_exit or a process " <>
          "started there (#{Enum.join(files, ", ")}), so every test of the file runs for each",
      suggestion:
        "set that state up per test (setup with start_supervised!), so each hit belongs to " <>
          "the test that made it"
    }
  end

  defp plural(1, one, _many), do: one
  defp plural(_n, _one, many), do: many

  # Declarations -------------------------------------------------------------------------

  defp declarations(nil, _mutants, _hashes), do: []

  defp declarations(%WarmSafe{entries: entries}, mutants, hashes) do
    core =
      for %Mutant{core?: true} = m <- mutants, into: MapSet.new(), do: WarmSafe.function_key(m)

    for entry <- entries do
      hash = current_hash(hashes, entry["file"], entry["function"])

      %{
        function: entry["function"],
        name: WarmSafe.name(entry["function"]),
        state: WarmSafe.state(entry, hash, MapSet.member?(core, entry["function"])),
        by: entry["by"],
        acked: WarmSafe.acked?(entry),
        reason: entry["reason"],
        pairs: get_in(entry, ["evidence", "pairs"])
      }
    end
  end
end
