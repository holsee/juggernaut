defmodule Juggernaut.View do
  alias Juggernaut.Error
  alias Juggernaut.Mutant
  alias Juggernaut.Result
  alias Juggernaut.Run
  alias Juggernaut.Schemata.Unit
  alias Juggernaut.View.Agent
  alias Juggernaut.View.Github
  alias Juggernaut.View.Human
  alias Juggernaut.View.JSON
  alias Juggernaut.View.Markdown
  alias Juggernaut.View.MTE

  @options_schema [
    thresholds: [
      type: :keyword_list,
      default: [],
      doc: "The configured thresholds (`.juggernaut.exs` `thresholds`).",
      keys: [
        core: [type: {:in, 0..100}, default: 100, doc: "Minimum score of core mutants."],
        changed: [type: {:in, 0..100}, default: 80, doc: "Minimum score elsewhere."],
        per: [type: {:in, [:file, :run]}, default: :file, doc: "Per file or per run."]
      ]
    ],
    timeouts: [
      type: {:in, [:killed, :survived]},
      default: :killed,
      doc: "How a `timeout` kill is scored; `:survived` lists it with the survivors."
    ],
    page: [type: :pos_integer, default: 1, doc: "Page of survivors to show."],
    per_page: [type: :pos_integer, default: 20, doc: "Survivors per page."],
    sources: [
      type: {:map, :string, :string},
      default: %{},
      doc: "Original source text by file path, for excerpts and the MTE export."
    ],
    test_files: [
      type: {:list, :string},
      default: [],
      doc: "Test files that exist, for the suggested test file."
    ],
    ansi: [type: :boolean, default: false, doc: "Colour the human output."],
    report: [
      type: :boolean,
      default: false,
      doc: "Stream: end with a `report` event holding the agent document."
    ],
    ci: [type: :boolean, default: false, doc: "MTE `system.ci`."],
    unfinished_run: [
      type: {:or, [{:in, [nil]}, {:map, :atom, :any}]},
      default: nil,
      doc:
        "A later run that left no record (`Juggernaut.Store.Unfinished.latest/2`), for the " <>
          "views of a recorded run."
    ]
  ]

  @schema NimbleOptions.new!(@options_schema)

  @moduledoc """
  The output formats of a run (design notes §5, §11) and the pieces they share.

  Every view is a pure function of a `Juggernaut.Run` (and, for the live view, of the run's
  events) plus options; none reads engine internals, the clock or the filesystem. The
  caller supplies what a view cannot know from the run: the configured thresholds, how
  timeouts are scored, the source text of the mutated files and the test files that exist.

  `render/3` picks a format by its `--format` name:

    * `:human` - `Juggernaut.View.Human`
    * `:agent` - `Juggernaut.View.Agent`
    * `:json` - `Juggernaut.View.MTE` (mutation-testing-elements)
    * `:markdown` - `Juggernaut.View.Markdown`
    * `:github` - `Juggernaut.View.Github`

  ## Options

  #{NimbleOptions.docs(@schema)}
  """

  @type options :: %{
          thresholds: keyword(),
          timeouts: :killed | :survived,
          page: pos_integer(),
          per_page: pos_integer(),
          sources: %{String.t() => String.t()},
          test_files: [String.t()],
          ansi: boolean(),
          report: boolean(),
          ci: boolean(),
          unfinished_run: Juggernaut.Store.Unfinished.t() | nil
        }

  @typedoc "How a listed mutant is shown: survived, not covered, or a timeout scored as survived."
  @type survivor_status :: :survived | :no_coverage | :timeout

  @typedoc "A listed mutant with its result."
  @type survivor :: {Mutant.t(), Result.t(), survivor_status()}

  @typedoc "Where a page of survivors sits in the whole list."
  @type page :: %{
          page: pos_integer(),
          per_page: pos_integer(),
          total: non_neg_integer(),
          more: non_neg_integer()
        }

  @def_head ~r/^\s*(def|defp|defmacro|defmacrop)\s/
  @excerpt_lookback 20
  @excerpt_before 3
  @excerpt_after 3

  @doc "Renders a finished `run` in `format` (a `--format` name) as iodata."
  @spec render(:human | :agent | :json | :markdown | :github, Run.t(), keyword() | options()) ::
          iodata()
  def render(:human, run, opts), do: Human.render(run, opts)
  def render(:agent, run, opts), do: Agent.render(run, opts)
  def render(:json, run, opts), do: MTE.render(run, opts)
  def render(:markdown, run, opts), do: Markdown.render(run, opts)
  def render(:github, run, opts), do: Github.render(run, opts)

  @doc """
  Validates view options, a keyword list or a map (such as one this returned), and fills
  the defaults. Raises `ArgumentError` when invalid.
  """
  @spec options!(keyword() | options()) :: options()
  def options!(opts) when is_map(opts), do: opts |> Map.to_list() |> options!()

  def options!(opts) when is_list(opts) do
    case NimbleOptions.validate(opts, @schema) do
      {:ok, valid} -> valid |> Map.new() |> Map.update!(:thresholds, &thresholds/1)
      {:error, error} -> raise ArgumentError, "invalid view options: " <> Exception.message(error)
    end
  end

  defp thresholds(given), do: Enum.map([:core, :changed, :per], &{&1, Keyword.fetch!(given, &1)})

  @doc """
  The mutants listed as survivors, core first, then by file, line and id: `survived` and
  `no_coverage` results, and `timeout` kills when timeouts are scored as survived.
  """
  @spec survivors(Run.t(), options()) :: [survivor()]
  def survivors(%Run{} = run, opts) do
    run.mutants
    |> Enum.flat_map(fn mutant ->
      result = Map.get(run.results, mutant.id)

      case survivor_status(result, opts.timeouts) do
        nil -> []
        status -> [{mutant, result, status}]
      end
    end)
    |> Enum.sort_by(fn {mutant, _result, _status} ->
      {not mutant.core?, mutant.file, Mutant.line(mutant), mutant.id}
    end)
  end

  @doc """
  The mutants killed only by integration tests (`Juggernaut.Result.integration_only?/1`:
  every unit test of their selection passed first), core first, then by file, line and
  id. They count as killed; a timeout kill scored as survived is a survivor instead
  (`survivors/2`), so it is not listed here.
  """
  @spec integration_only(Run.t(), options()) :: [{Mutant.t(), Result.t()}]
  def integration_only(%Run{} = run, opts) do
    run.mutants
    |> Enum.flat_map(fn mutant ->
      result = Map.get(run.results, mutant.id)

      if integration_only?(result, opts.timeouts),
        do: [{mutant, result}],
        else: []
    end)
    |> Enum.sort_by(fn {mutant, _result} ->
      {not mutant.core?, mutant.file, Mutant.line(mutant), mutant.id}
    end)
  end

  defp integration_only?(nil, _timeouts), do: false

  defp integration_only?(result, timeouts),
    do: Result.integration_only?(result) and survivor_status(result, timeouts) == nil

  @doc "How a result is listed among the survivors, or `nil` when it is not a survivor."
  @spec survivor_status(Result.t() | nil, :killed | :survived) :: survivor_status() | nil
  def survivor_status(%Result{status: :survived}, _timeouts), do: :survived
  def survivor_status(%Result{status: :no_coverage}, _timeouts), do: :no_coverage
  def survivor_status(%Result{status: :killed, kill_kind: :timeout}, :survived), do: :timeout
  def survivor_status(_result, _timeouts), do: nil

  @doc """
  What kind of exit 3 the harness errors among `mutants` make (`nil` when there are
  none): the category they share (`Juggernaut.Error.reason_category/1`), else
  `harness_error`; `retry`, whether a retry can help each of them; and a message that
  counts them. The agent summary and the `check` document carry it as `error`.
  """
  @spec harness_error([Mutant.t()], %{String.t() => Result.t()}) ::
          %{category: String.t(), retry: boolean(), message: String.t()} | nil
  def harness_error(mutants, results) do
    kinds =
      for %Mutant{id: id} <- mutants,
          %Result{status: :harness_error, reason: reason} <- [results[id]],
          do: Error.reason_category(reason)

    case kinds do
      [] ->
        nil

      kinds ->
        categories = kinds |> Enum.map(&elem(&1, 0)) |> Enum.uniq()

        %{
          category: if(match?([_one], categories), do: hd(categories), else: "harness_error"),
          retry: Enum.all?(kinds, &elem(&1, 1)),
          message: "#{count(length(kinds), "mutant", "mutants")} hit a harness error"
        }
    end
  end

  @doc """
  The line that says what kind of exit 3 a run's harness errors make (`harness_error/2`):
  their count, then their category and whether a retry can help
  (`Juggernaut.Error.retry_line/2`), as the stderr lines end; `nil` for a run without
  one. The human, markdown and GitHub documents show it.
  """
  @spec harness_error_line(Run.t()) :: String.t() | nil
  def harness_error_line(%Run{} = run) do
    case harness_error(run.mutants, run.results) do
      nil ->
        nil

      error ->
        "#{error.message}, so the run exits 3 (not a verdict on the tests); " <>
          Error.retry_line(error.category, error.retry)
    end
  end

  @doc """
  The core patterns of `run` that named no source file (HOL-176): `[]` when every one
  did, or for a run recorded before they were kept.
  """
  @spec unmatched_core(Run.t()) :: [String.t()]
  def unmatched_core(%Run{scope: scope}), do: Map.get(scope, :unmatched_core, [])

  @doc """
  The line that warns of the core patterns of `run` that named no source file
  (`unmatched_core/1`), each written by `name`, as stderr warns of them; `nil` when there
  are none. The human, markdown and GitHub documents show it.
  """
  @spec unmatched_core_line(Run.t(), (String.t() -> String.t())) :: String.t() | nil
  def unmatched_core_line(%Run{} = run, name \\ & &1) do
    case unmatched_core(run) do
      [] ->
        nil

      [pattern] ->
        "the core pattern #{name.(pattern)} names no source file under paths (less " <>
          "exclude), so the code it means is held to the changed threshold, not the core one"

      patterns ->
        "the core patterns #{Enum.map_join(patterns, ", ", name)} name no source file " <>
          "under paths (less exclude), so the code they mean is held to the changed " <>
          "threshold, not the core one"
    end
  end

  @doc """
  The core files of `run` planned whole that scored no mutant (HOL-185): `[]` when every
  one scored, or for a run recorded before they were kept.
  """
  @spec unscored_core(Run.t()) :: [String.t()]
  def unscored_core(%Run{scope: scope}), do: Map.get(scope, :unscored_core, [])

  @doc """
  The line that warns of the core files of `run` that scored no mutant
  (`unscored_core/1`), each written by `name`; `nil` when there are none. The human,
  markdown and GitHub documents show it, and stderr warns of it in the same words
  (`unscored_core_message/2`).
  """
  @spec unscored_core_line(Run.t(), (String.t() -> String.t())) :: String.t() | nil
  def unscored_core_line(%Run{} = run, name \\ & &1) do
    case unscored_core(run) do
      [] -> nil
      files -> unscored_core_message(files, name)
    end
  end

  @doc "The warning that names core `files` that scored no mutant, each written by `name`."
  @spec unscored_core_message([String.t(), ...], (String.t() -> String.t())) :: String.t()
  def unscored_core_message(files, name \\ & &1)

  def unscored_core_message([file], name) do
    "the core file #{name.(file)} scored no mutant: it holds no code Juggernaut mutates, " <>
      "or every mutant in it was ignored, equivalent, not compiled or unproven, so no test " <>
      "of it was measured"
  end

  def unscored_core_message(files, name) do
    "the core files #{Enum.map_join(files, ", ", name)} scored no mutant: they hold no " <>
      "code Juggernaut mutates, or every mutant in them was ignored, equivalent, not " <>
      "compiled or unproven, so no test of them was measured"
  end

  @doc """
  The invalid mutants of `run` (HOL-382): those the build could not include
  (`compile_error`), each with its result, in the run's order. They are not scored. Each
  has a cause (`invalid_cause/1`): the compiler rejected it (inside a macro's own language,
  such as an Ecto query, the macro belongs in `raw_calls`; in plain Elixir it is a mutator
  bug to report), or the build cannot include it by design, a known limit (in a macro
  body, say).
  """
  @spec invalid_mutants(Run.t()) :: [{Mutant.t(), Result.t()}]
  def invalid_mutants(%Run{mutants: mutants, results: results}) do
    for mutant <- mutants,
        %Result{status: :compile_error} = result <- [results[mutant.id]],
        do: {mutant, result}
  end

  @doc """
  Why the build could not include an invalid mutant: `"rejected"`, the compiler rejected
  it (in plain Elixir a mutator bug; in a macro's own language, a macro for `raw_calls`),
  or `"limit"`, it cannot include it by design
  (`Juggernaut.Schemata.Unit.limit?/1`).
  """
  @spec invalid_cause(Result.t()) :: String.t()
  def invalid_cause(%Result{reason: reason}),
    do: if(Unit.limit?(reason), do: "limit", else: "rejected")

  @doc """
  The invalid mutants of `run` that the compiler rejected (`invalid_cause/1`): each is a
  mutator bug or a macro to list in `raw_calls`, so every view names it.
  """
  @spec rejected_mutants(Run.t()) :: [{Mutant.t(), Result.t()}]
  def rejected_mutants(%Run{} = run),
    do:
      Enum.filter(invalid_mutants(run), fn {_m, result} -> invalid_cause(result) == "rejected" end)

  @doc """
  The line that warns of the rejected mutants of `run` (`rejected_mutants/1`): how many,
  then the first five as `file:line operator`, each written by `name`; `nil` when there
  are none. The human and markdown views show it.
  """
  @spec invalid_line(Run.t(), (String.t() -> String.t())) :: String.t() | nil
  def invalid_line(%Run{} = run, name \\ & &1) do
    case rejected_mutants(run) do
      [] ->
        nil

      invalid ->
        {listed, rest} = Enum.split(invalid, 5)
        sites = Enum.map(listed, fn {m, _result} -> name.(invalid_site(m)) end)
        more = if rest == [], do: [], else: ["#{length(rest)} more"]

        invalid_count(length(invalid)) <> ": " <> Enum.join(sites ++ more, ", ")
    end
  end

  @doc """
  How many mutants the compiler rejected, and why that matters: `1 invalid mutant was
  dropped: the compiler rejected it, so it is not scored; if it is in a macro's own language
  (an Ecto query), list the macro in raw_calls, otherwise it is a mutator bug to report`.
  """
  @spec invalid_count(pos_integer()) :: String.t()
  def invalid_count(1),
    do:
      "1 invalid mutant was dropped: the compiler rejected it, so it is not scored; " <>
        "if it is in a macro's own language (an Ecto query), list the macro in raw_calls, " <>
        "otherwise it is a mutator bug to report"

  def invalid_count(n),
    do:
      "#{n} invalid mutants were dropped: the compiler rejected them, so they are not scored; " <>
        "if one is in a macro's own language (an Ecto query), list the macro in raw_calls, " <>
        "otherwise each is a mutator bug to report"

  @doc """
  The one line that tells of the invalid mutants of `run` that the build cannot include
  by design (`invalid_cause/1` `"limit"`): how many, that it is a known limit, and where
  each is listed; `nil` when there are none. Every view but the agent and JSON documents
  (which list each one) shows it.
  """
  @spec limit_line(Run.t()) :: String.t() | nil
  def limit_line(%Run{} = run) do
    case Enum.count(invalid_mutants(run), fn {_m, r} -> invalid_cause(r) == "limit" end) do
      0 ->
        nil

      n ->
        "#{count(n, "mutant was", "mutants were")} left out, not scored: the build cannot " <>
          "include #{if n == 1, do: "it", else: "them"} by design (a macro body, a default " <>
          "argument of a lifted function, or code it cannot place), a known limit; " <>
          "invalid_mutants in the agent document lists each with its reason"
    end
  end

  @doc "Where an invalid mutant is and which operator made it: `lib/a.ex:12 atom`."
  @spec invalid_site(Mutant.t()) :: String.t()
  def invalid_site(%Mutant{} = mutant),
    do: "#{mutant.file}:#{Mutant.line(mutant)} #{mutant.operator}"

  @doc """
  What widened the `--changed` scope of `run` (HOL-212): `%{"by" => files, "core" =>
  boolean}`, or nil when nothing did, for the agent and JSON documents.
  """
  @spec widened(Run.t()) :: %{String.t() => [String.t()] | boolean()} | nil
  def widened(%Run{scope: %{widened: %{by: by, core: core}}}), do: %{"by" => by, "core" => core}
  def widened(%Run{}), do: nil

  @doc """
  The line that says what widened the `--changed` scope of `run`, each file written by
  `name`, as stderr says it: `{:widened, line}` when the core was added, `{:warning,
  line}` when there was no core file to add (so the run tested nothing more), `nil` when
  nothing widened it. The human and markdown documents show it.
  """
  @spec widened_line(Run.t(), (String.t() -> String.t())) ::
          {:widened | :warning, String.t()} | nil
  def widened_line(%Run{} = run, name \\ & &1) do
    case run.scope do
      %{widened: %{by: by, core: core}} ->
        kind = if core, do: :widened, else: :warning
        {kind, Juggernaut.Plan.widening_message(Enum.map_join(by, ", ", name), core)}

      _unwidened ->
        nil
    end
  end

  @doc """
  What `run` says of its new ignore comments (`Juggernaut.Ignore.Added`, HOL-597), as the
  human, markdown and GitHub documents show it: `{:new, line}`, the line to write before
  their list; `{:none, line}`, when it compared and none is new; `{:not_compared, line}`,
  when it had nothing to compare with; nil for a run without a summary.
  """
  @spec new_ignores(Run.t()) :: {:new | :none | :not_compared, String.t()} | nil
  def new_ignores(%Run{summary: nil}), do: nil

  def new_ignores(%Run{summary: %{new_ignores: [], new_ignores_since: nil}}),
    do:
      {:not_compared,
       "not compared, so new ignore comments are not known (there is no base, no earlier " <>
         "comparable run at a commit git can read, the comparison failed (a warning says " <>
         "why), or the run is from before 0.6.1)"}

  def new_ignores(%Run{summary: %{new_ignores: [], new_ignores_since: since}}),
    do: {:none, "none new" <> ignores_since(since)}

  def new_ignores(%Run{summary: %{new_ignores_since: since}}),
    do: {:new, "new" <> ignores_since(since)}

  defp ignores_since(nil), do: ""
  defp ignores_since(%{"basis" => "base", "commit" => commit}), do: " since the base #{commit}"

  defp ignores_since(%{"commit" => commit, "run_id" => run}),
    do: " since #{commit} (run #{run})"

  @doc """
  An entry of `new_ignores` as `file:line`, its comment (the prefix and the filter) and its
  reason (`""` without one).
  """
  @spec new_ignore(map()) :: {String.t(), String.t(), String.t()}
  def new_ignore(ignore) do
    filter = ignore["filter"] || []
    filter = if filter == [], do: "", else: "[#{Enum.join(filter, ",")}]"

    {"#{ignore["file"]}:#{ignore["line"]}", "#{ignore["prefix"]}#{filter}",
     ignore["reason"] || ""}
  end

  @doc """
  The changed test files of `run` the coverage index did not know (less those added since
  the base), each with the source
  files it was followed by name (none: by nothing) (HOL-299): `[]` when there were none,
  or for a run recorded before they were kept.
  """
  @spec followed_by_name(Run.t()) :: [Run.followed()]
  def followed_by_name(%Run{scope: scope}), do: Map.get(scope, :followed_by_name, [])

  @doc """
  The line that warns of the changed tests of `run` followed by name
  (`followed_by_name/1`), each file written by `name`; `nil` when there are none. The
  human, markdown and GitHub documents show it.
  """
  @spec followed_by_name_line(Run.t(), (String.t() -> String.t())) :: String.t() | nil
  def followed_by_name_line(%Run{} = run, name \\ & &1) do
    case followed_by_name(run) do
      [] ->
        nil

      [one] ->
        "a changed test the coverage index does not know was followed by name, not only by " <>
          "what it ran: #{followed(one, name)} (--require-index refuses one whose coverage " <>
          "at the base is lost)"

      tests ->
        "#{length(tests)} changed tests the coverage index does not know were followed by " <>
          "name, not only by what they ran: " <>
          "#{Enum.map_join(tests, "; ", &followed(&1, name))} " <>
          "(--require-index refuses those whose coverage at the base is lost)"
    end
  end

  @doc """
  `followed_by_name/1` as the agent and `--format json` documents list it: each `test`
  and its `sources`.
  """
  @spec followed_by_name_document(Run.t()) :: [Jason.OrderedObject.t()]
  def followed_by_name_document(%Run{} = run) do
    for %{test: test, sources: sources} <- followed_by_name(run),
        do: JSON.object([{"test", test}, {"sources", sources}])
  end

  @doc """
  The coverage index `run` found in a store it moved aside (`Juggernaut.Store.Layout`), by
  its path there, so a lost index is never silent (HOL-320); `nil` when it moved none.
  """
  @spec index_moved_aside(Run.t()) :: String.t() | nil
  def index_moved_aside(%Run{scope: scope}), do: Map.get(scope, :index_moved_aside)

  @doc """
  The warning for a coverage index moved aside at `path` (or in `run`), written by `name`;
  `nil` without one. The run's warning event and the human, markdown and GitHub documents
  say it.
  """
  @spec index_moved_aside_line(String.t() | Run.t() | nil, (String.t() -> String.t())) ::
          String.t() | nil
  def index_moved_aside_line(path_or_run, name \\ & &1)

  def index_moved_aside_line(%Run{} = run, name),
    do: index_moved_aside_line(index_moved_aside(run), name)

  def index_moved_aside_line(nil, _name), do: nil

  def index_moved_aside_line(path, name) do
    "the store was not one this Juggernaut can read or adopt, so it was moved aside with " <>
      "its coverage index, #{name.(path)}, which is not used: changed tests are followed by " <>
      "name and every test file is probed again (see Restoring the coverage index in CI, in " <>
      "the configuration guide)"
  end

  @doc """
  `[{"index_moved_aside", path}]` for the agent and `--format json` documents of a run that
  moved a coverage index aside, `[]` for any other: the key is there only when it says
  something, so other documents are unchanged (HOL-320).
  """
  @spec index_moved_aside_fields(Run.t()) :: [{String.t(), String.t()}]
  def index_moved_aside_fields(%Run{} = run) do
    case index_moved_aside(run) do
      nil -> []
      path -> [{"index_moved_aside", path}]
    end
  end

  defp followed(%{test: test, sources: []}, name), do: "#{name.(test)} by nothing"

  defp followed(%{test: test, sources: sources}, name),
    do: "#{name.(test)} by #{Enum.map_join(sources, ", ", name)}"

  @doc "One page of `items` and where it sits. A page past the end is empty."
  @spec page([term()], pos_integer(), pos_integer()) :: {[term()], page()}
  def page(items, page, per_page) do
    total = length(items)
    shown = Enum.slice(items, (page - 1) * per_page, per_page)
    more = max(total - page * per_page, 0)
    {shown, %{page: page, per_page: per_page, total: total, more: more}}
  end

  @doc """
  The command that shows the page after `page` of `run_id`'s survivors, in `format` (`nil`
  for human output). It always names `--per-page`, so following it shows the next items
  whatever page size the current output used.
  """
  @spec next_page_command(String.t(), page(), atom() | nil) :: String.t()
  def next_page_command(run_id, page, format),
    do: page_command(run_id, page.page + 1, page.per_page, format)

  @doc """
  The command that shows page `number` of `run_id`'s survivors at `per_page` a page, in
  `format` (`nil` for human output).
  """
  @spec page_command(String.t(), pos_integer(), pos_integer(), atom() | nil) :: String.t()
  def page_command(run_id, number, per_page, format) do
    "mix juggernaut.survivors --run #{run_id} --page #{number} --per-page #{per_page}" <>
      format_flag(format)
  end

  @doc "The number of the last page of `page`'s list; `0` when the list is empty."
  @spec last_page(page()) :: non_neg_integer()
  def last_page(%{total: total, per_page: per_page}), do: div(total + per_page - 1, per_page)

  defp format_flag(nil), do: ""
  defp format_flag(format), do: " --format #{format}"

  @doc """
  The mutant of `run` named by `ref` (design notes §3): its full short id, its hash part, or
  a unique prefix of 4 or more hex digits of the hash. An unknown or ambiguous `ref` is a
  usage error (exit 2); an ambiguous one lists the candidates.
  """
  @spec find_mutant(Run.t(), String.t()) :: {:ok, Mutant.t()} | {:error, Error.t()}
  def find_mutant(%Run{} = run, ref) do
    case Enum.find(run.mutants, &(&1.id == ref)) do
      nil -> by_hash(run, ref)
      mutant -> {:ok, mutant}
    end
  end

  defp by_hash(run, ref) do
    matches =
      if Regex.match?(~r/\A[0-9a-f]{4,}\z/, ref),
        do: Enum.filter(run.mutants, &String.starts_with?(hash(&1.id), ref)),
        else: []

    case matches do
      [mutant] -> {:ok, mutant}
      [] -> {:error, Error.usage("unknown mutant #{ref} in run #{run.id}", %{mutant: ref})}
      many -> {:error, ambiguous(run, ref, Enum.map(many, & &1.id))}
    end
  end

  defp ambiguous(run, ref, ids) do
    Error.usage(
      "ambiguous mutant #{ref} in run #{run.id}: #{Enum.join(ids, ", ")}",
      %{mutant: ref, candidates: ids}
    )
  end

  @doc "The result of `mutant` in `run`; a mutant without one never ran (`:pending`)."
  @spec result(Run.t(), Mutant.t()) :: Result.t()
  def result(%Run{results: results}, %Mutant{id: id}),
    do: Map.get(results, id, %Result{mutant_id: id, status: :pending})

  @doc "The hash part of a short id (`Grant.check/2:relational:4be1c09` → `4be1c09`)."
  @spec hash(String.t()) :: String.t()
  def hash(mutant_id), do: mutant_id |> String.split(":") |> List.last()

  @doc "The command that re-checks one mutant, in `format` (`nil` for human output)."
  @spec verify_command(String.t(), atom() | nil) :: String.t()
  def verify_command(mutant_id, nil), do: "mix juggernaut.check " <> hash(mutant_id)

  def verify_command(mutant_id, format), do: verify_command(mutant_id, nil) <> format_flag(format)

  @doc """
  Where a test that kills the mutant belongs: the nearest miss's test file, else the
  conventional test file (`lib/a/b.ex` → `test/a/b_test.exs`) when it exists, else `nil`.
  """
  @spec suggested_test_file(Mutant.t(), Result.t(), [String.t()]) :: String.t() | nil
  def suggested_test_file(_mutant, %Result{nearest_miss: %{test: test}}, _test_files),
    do: test_file(test)

  def suggested_test_file(%Mutant{file: file}, _result, test_files) do
    conventional = conventional_test_file(file)
    if conventional in test_files, do: conventional
  end

  @doc "The file part of a `file:line` test id."
  @spec test_file(String.t()) :: String.t()
  def test_file(test_id), do: String.replace(test_id, ~r/:\d+\z/, "")

  @doc """
  The conventional test file of a source file: `lib/a/b.ex` → `test/a/b_test.exs`, and in
  an umbrella `apps/x/lib/a.ex` → `apps/x/test/a_test.exs`. The first `lib` segment becomes
  `test`; a path without one has its first segment replaced (`gates/x.ex` → `test/x_test.exs`).
  """
  @spec conventional_test_file(String.t()) :: String.t()
  def conventional_test_file(file) do
    parts = Path.split(file)

    parts
    |> List.replace_at(Enum.find_index(parts, &(&1 == "lib")) || 0, "test")
    |> Path.join()
    |> String.replace_suffix(".ex", "_test.exs")
  end

  @doc """
  The source lines around a mutant: from the nearest `def`/`defp`/`defmacro(p)` head at
  most #{@excerpt_lookback} lines above it (else #{@excerpt_before} lines above) to
  #{@excerpt_after} lines below. `nil` when the file's source was not given.
  """
  @spec excerpt(Mutant.t(), %{String.t() => String.t()}) ::
          %{start_line: pos_integer(), lines: [String.t()]} | nil
  def excerpt(%Mutant{file: file} = mutant, sources) do
    case Map.fetch(sources, file) do
      {:ok, source} ->
        excerpt_lines(
          source |> String.split(["\r\n", "\n"]) |> List.to_tuple(),
          Mutant.line(mutant)
        )

      :error ->
        nil
    end
  end

  defp excerpt_lines(lines, line) do
    line = min(line, tuple_size(lines))
    first = def_head(lines, line)
    last = min(line + @excerpt_after, tuple_size(lines))
    %{start_line: first, lines: Enum.map(first..last//1, &elem(lines, &1 - 1))}
  end

  defp def_head(lines, line) do
    floor = max(line - @excerpt_lookback, 1)
    fallback = max(line - @excerpt_before, 1)
    Enum.find(line..floor//-1, fallback, &(elem(lines, &1 - 1) =~ @def_head))
  end

  @doc "The run's phases as `{name, duration_ms}`, in run order."
  @spec phases(Run.t()) :: [{String.t(), non_neg_integer()}]
  def phases(%Run{phases: phases}),
    do: Enum.map(phases, &{Atom.to_string(&1.name), &1.duration_ms})

  @doc ~S'A duration for people: `850 ms`, `3.1 s`, `2 min 05 s`.'
  @spec duration(non_neg_integer()) :: String.t()
  def duration(ms) when ms < 1_000, do: "#{ms} ms"
  # One decimal rounds 59_950 ms and up to "60.0 s", so those take the minute form.
  def duration(ms) when ms < 59_950, do: :erlang.float_to_binary(ms / 1_000, decimals: 1) <> " s"

  def duration(ms) do
    seconds = div(ms + 500, 1_000)

    "#{div(seconds, 60)} min #{seconds |> rem(60) |> Integer.to_string() |> String.pad_leading(2, "0")} s"
  end

  @doc "Rows of cells as left-aligned text columns, each padded to its widest cell."
  @spec columns([[String.t()]]) :: [String.t()]
  def columns(rows) do
    widths =
      rows
      |> Enum.zip_with(& &1)
      |> Enum.map(fn column -> column |> Enum.map(&String.length/1) |> Enum.max() end)

    Enum.map(rows, fn cells ->
      cells
      |> Enum.zip(widths)
      |> Enum.map_join("  ", fn {cell, width} -> String.pad_trailing(cell, width) end)
      |> String.trim_trailing()
    end)
  end

  @doc "A mutant's family for people: `relational:>=`, or the operator alone."
  @spec family(Mutant.t()) :: String.t()
  def family(%Mutant{operator: operator, variant: nil}), do: "#{operator}"
  def family(%Mutant{operator: operator, variant: variant}), do: "#{operator}:#{variant}"

  @selection_text %{
    tests: "the tests that ran the mutated code in the coverage probe",
    file:
      "every test of the test file the unattributed hits came from (setup_all, on_exit " <>
        "or a process its tests started), with the tests of other files that ran the code",
    suite: "the whole suite: unattributed hits not confined to one test file",
    warm_first:
      "the code ran while the application started, and the tests that run it again " <>
        "killed it on a warm worker (its control passed), so the boot lane did not run it",
    boot: "boot lane: the code ran while the application started",
    reconfirm: "reconfirmed on a fresh worker with every test file covering its module",
    none: "no tests ran"
  }

  @doc """
  What a selection (`t:Juggernaut.Result.selection/0`) runs, for people. The run's own
  counted reason, when it has one, is the result's `reason`.
  """
  @spec selection_text(Result.selection()) :: String.t()
  def selection_text(selection), do: Map.fetch!(@selection_text, selection)

  @doc "A percentage for people: `97.4%`, or `-` when nothing was scored."
  @spec percent(number() | nil) :: String.t()
  def percent(nil), do: "-"
  def percent(score), do: :erlang.float_to_binary(score / 1, decimals: 1) <> "%"

  @doc """
  The files of `run` with unproven mutants (status `unproven`: not decided, whatever the
  reason), core files first, then by file: each with whether it is core, how many and the
  first line of the first one's reason (`nil` when none was recorded).
  """
  @spec unproven(Run.t()) :: [
          %{file: String.t(), core?: boolean(), count: pos_integer(), reason: String.t() | nil}
        ]
  def unproven(%Run{mutants: mutants, results: results}) do
    mutants
    |> Enum.filter(&match?(%Result{status: :unproven}, results[&1.id]))
    |> Enum.group_by(& &1.file)
    |> Enum.map(fn {file, [first | _] = listed} ->
      %{
        file: file,
        core?: Enum.any?(listed, & &1.core?),
        count: length(listed),
        reason: first_line(results[first.id].reason)
      }
    end)
    |> Enum.sort_by(&{not &1.core?, &1.file})
  end

  defp first_line(nil), do: nil
  defp first_line(reason), do: reason |> String.split("\n") |> hd()

  @doc "The files of `run` that hold core mutants."
  @spec core_files(Run.t()) :: MapSet.t(String.t())
  def core_files(%Run{mutants: mutants}),
    do: for(%Mutant{core?: true, file: file} <- mutants, into: MapSet.new(), do: file)

  @doc "`n` followed by the singular or plural noun."
  @spec count(non_neg_integer(), String.t(), String.t()) :: String.t()
  def count(1, singular, _plural), do: "1 " <> singular
  def count(n, _singular, plural), do: "#{n} " <> plural

  @doc "The scope of a run for people: `changed vs main (2 files)`, `full`, `full + core`, ..."
  @spec scope(Run.t()) :: String.t()
  def scope(%Run{scope: scope}) do
    base =
      case scope do
        %{kind: :changed, ref: ref} when is_binary(ref) -> "changed vs " <> ref
        %{kind: :since, ref: ref} -> "since " <> to_string(ref)
        %{kind: kind} -> Atom.to_string(kind)
      end

    files =
      case scope.files do
        [] -> ""
        files -> " (" <> count(length(files), "file", "files") <> ")"
      end

    base <> files <> core_text(scope)
  end

  @doc "` + core` for a scope that adds the core (`--core`), else empty."
  @spec core_text(map()) :: String.t()
  def core_text(%{core: true}), do: " + core"
  def core_text(_scope), do: ""

  @doc """
  The reuse note: how many results were reused and the run time recorded for them. Time
  saved is only ever reported from these recorded durations, never measured or estimated.
  """
  @spec reused(%{results: non_neg_integer(), recorded_ms: non_neg_integer()}) :: String.t() | nil
  def reused(%{results: 0}), do: nil

  def reused(%{results: n, recorded_ms: ms}) do
    "Reused #{count(n, "result", "results")} (recorded run time #{duration(ms)}; " <>
      "from the recorded durations of the reused results, not measured in this run)"
  end
end
