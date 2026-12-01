defmodule Juggernaut.Install do
  @moduledoc """
  The file edits behind `mix juggernaut.install` (design notes §3), as pure functions of
  file contents, so they are tested without Igniter and the installer stays a thin layer
  over them. Each edit detects its own earlier application, which keeps the installer
  idempotent.
  """

  @ecto_raw_calls [
    {Ecto.Query, :from},
    {Ecto.Schema, :schema},
    {Ecto.Schema, :embedded_schema}
  ]

  @skill ".claude/skills/juggernaut/SKILL.md"
  @start "<!-- juggernaut:start -->"
  @stop "<!-- juggernaut:end -->"

  @build_ignored ~r{\A/?_build(/|/juggernaut/?)?\z}

  @doc "The `raw_calls` written when the project depends on `ecto_sql`."
  @spec ecto_raw_calls() :: [tuple()]
  def ecto_raw_calls, do: @ecto_raw_calls

  @doc """
  The contents of a new `.juggernaut.exs`. Options: `:ecto?` adds the Ecto compile-time
  macros to `raw_calls`; `:raw_calls` and `:skip_calls` add converted routes;
  `:integration_tags` (found by `integration_tags/1`) join `:integration` as the tags of
  the integration test lane (`test_lanes`).
  """
  @spec config_file(keyword()) :: String.t()
  def config_file(opts \\ []) do
    tags = Enum.uniq([:integration | Keyword.get(opts, :integration_tags, [])])

    """
    # Juggernaut mutation testing. Every key is optional; see `mix help juggernaut`.
    [
      # Source roots to mutate.
      paths: ["lib"],
      # Files or modules held to the core threshold, e.g. "lib/my_app/billing.ex".
      core: [],
      # core: minimum score of core mutants; changed: minimum score of each other file.
      thresholds: [core: 100, changed: 80],
      # Integration tests (these tags, or files under test/integration/) run only for the
      # mutants the unit tests leave alive; a mutant only they kill is reported apart.
      test_lanes: [integration: [tags: #{inspect(tags)}]]#{calls(opts)}
    ]
    """
    |> Code.format_string!()
    |> IO.iodata_to_binary()
    |> Kernel.<>("\n")
  end

  # Tag names that mark a test as an integration test by convention. Only these are
  # recognised (each is an atom here already), so nothing read from a test file becomes
  # an atom.
  @integration_tags ~w(integration external e2e end_to_end acceptance feature browser db
                       database network system)a
  @tag_names Map.new(@integration_tags, &{Atom.to_string(&1), &1})
  @tag_pattern ~r/@(?:module|describe)?tag\s+(?::(\w+)\b|(\w+):\s*true\b)/

  @doc """
  The conventional integration tags (`integration`, `external`, `e2e`, `end_to_end`,
  `acceptance`, `feature`, `browser`, `db`, `database`, `network`, `system`) that the test
  files `sources` (their contents) set with `@tag`, `@describetag` or `@moduletag`, as
  `:name` or `name: true`; sorted. Other tags are left out.
  """
  @spec integration_tags([String.t()]) :: [atom()]
  def integration_tags(sources) do
    for source <- sources,
        [_ | names] <- Regex.scan(@tag_pattern, source),
        name <- names,
        tag = Map.get(@tag_names, name),
        uniq: true do
      tag
    end
    |> Enum.sort()
  end

  defp calls(opts) do
    raw = if(opts[:ecto?], do: @ecto_raw_calls, else: []) ++ Keyword.get(opts, :raw_calls, [])
    skip = Keyword.get(opts, :skip_calls, [])

    [
      raw != [] &&
        ",\n  # Calls whose arguments are never mutated, such as compile-time macros.\n" <>
          "  raw_calls: #{inspect(Enum.uniq(raw), limit: :infinity)}",
      skip != [] &&
        ",\n  # Calls never mutated, with their arguments.\n" <>
          "  skip_calls: #{inspect(Enum.uniq(skip), limit: :infinity)}"
    ]
    |> Enum.filter(&is_binary/1)
    |> Enum.join()
  end

  @doc """
  `.gitignore` with `/_build/juggernaut/` appended, or `:unchanged` when `_build` (or
  `_build/juggernaut`) is already ignored. The committed triage file is never ignored.
  """
  @spec gitignore(String.t()) :: {:ok, String.t()} | :unchanged
  def gitignore(contents) do
    ignored? =
      contents
      |> String.split(["\r\n", "\n"])
      |> Enum.any?(&Regex.match?(@build_ignored, String.trim(&1)))

    if ignored?,
      do: :unchanged,
      else: {:ok, ensure_newline(contents) <> "\n# Juggernaut run data.\n/_build/juggernaut/\n"}
  end

  @doc """
  `AGENTS.md` with the Juggernaut section: replaced in place from its start marker to the
  first end marker after it, or to the end of the file when that end marker is missing;
  appended when there is no start marker; or the whole file when there is none (`nil`).
  """
  @spec agents(String.t() | nil) :: String.t()
  def agents(nil), do: agents_section() <> "\n"

  def agents(contents) do
    case :binary.split(contents, @start) do
      [before, section] -> before <> agents_section() <> after_section(section)
      [_none] -> ensure_newline(contents) <> "\n" <> agents_section() <> "\n"
    end
  end

  defp after_section(section) do
    case :binary.split(section, @stop) do
      [_old, rest] -> rest
      [_unterminated] -> "\n"
    end
  end

  defp ensure_newline(""), do: ""

  defp ensure_newline(contents) do
    if String.ends_with?(contents, "\n"), do: contents, else: contents <> "\n"
  end

  @doc "The marked `AGENTS.md` section."
  @spec agents_section() :: String.t()
  def agents_section do
    """
    #{@start}
    ## Mutation testing (Juggernaut)

    Set `JUGGERNAUT_FORMAT=agent` and `JUGGERNAUT_ACTOR=agent:<name>`. The skill in
    `#{@skill}` has the detail.

    - Lanes: `mix juggernaut --lane inner` after each edit (changed clauses, fail fast,
      advisory); `mix juggernaut` (the gate) before handing work over;
      `JUGGERNAUT_BASE=<last tag> mix juggernaut --lane release --core` before a tag or
      after changing what runs at app start (`config/`, `mix.lock`, `Application.start`,
      `test_helper.exs`): the core plus the changed files, every boot-set mutant fresh,
      nothing reused. `--full` only when a person asks.
    - Size a run first with `--dry-run`; a plan over `plan_limit` (5,000) is refused
      with exit 2: narrow it or ask a person, never pass `--size-ok` yourself.
    - Read `summary` first. Each survivor has a diff, the function's source, the tests that
      ran and a `verify` command; `not_scored` lists what could not be judged, with why.
    - Kill a survivor with a test that tells the two versions apart, then run its `verify`
      command (`mix juggernaut.check ID --format agent`; exit 0 is killed).
    - Exit codes: 0 passed, 1 gate failed or incomplete, 2 usage or configuration error,
      3 infrastructure error (not a verdict: report it, do not change tests for it).
    - `mix juggernaut.advise --format agent` says which mutants need a fresh boot or the
      integration tests, which tests are misclassified, and which seams would make them
      cheaper; `--verify` gathers warm/fresh evidence.
    - Output is paged, never silently cut: follow `next` for more survivors.
    - Ignore comments and triage claims need a reason and are listed in every summary. A
      person, never an agent, acknowledges a claim (`--ack`) or declares code warm-safe
      (`mix juggernaut.advise --warm-safe`): suggest it to them instead.
    #{@stop}\
    """
  end

  @doc "Where the agent skill is installed, relative to the project root."
  @spec skill_path() :: String.t()
  def skill_path, do: @skill

  @doc """
  The agent skill (`#{@skill}`): how to use Juggernaut, choose a lane, read the agent
  output, and tell when a fresh boot or the integration tests are needed. The file is
  Juggernaut's: `mix juggernaut.install --agents` writes it again when it differs.
  """
  @spec skill() :: String.t()
  def skill do
    """
    ---
    name: juggernaut
    description: Mutation testing with Juggernaut in this Elixir project. Use after changing code under lib/, before handing work over or merging, when the mutation gate fails, or when asked about survivors, test strength or slow mutation runs. Chooses the lane, reads the agent output, kills survivors with tests, and says when a fresh boot or the integration tests are needed.
    ---

    <!-- Written by mix juggernaut.install --agents; a later run replaces edits. -->

    # Mutation testing with Juggernaut

    Juggernaut makes small changes (mutants) to the code and checks that the tests fail.
    A survivor is behaviour no test pins down. Run every command with
    `JUGGERNAUT_FORMAT=agent` and `JUGGERNAUT_ACTOR=agent:<your name>`.

    ## Choose the lane

    | When | Command | What it costs and proves |
    | --- | --- | --- |
    | after each edit | `mix juggernaut --lane inner` | changed clauses only, stops at the first failure, reads the cache, no controls: fast, advisory |
    | before handing over or merging | `mix juggernaut` | the gate: changed files whole, kills controlled, core survivors re-run on a fresh worker |
    | before a tag, or after changing what runs at app start | `JUGGERNAUT_BASE=<last tag> mix juggernaut --lane release --core` | the decision core plus the files changed since the tag: nothing reused, every boot-set mutant on a fresh boot, warm-safe declarations ignored |

    `--core` adds the decision core (`core` in `.juggernaut.exs`) to any scope. `--full`
    (the whole tree) only when a person asks for it.

    For speed: keep `mix juggernaut --watch` (or `mix juggernaut.server`) running in a long
    session, scope runs (`--files PATH`, `--since REF`, or both: the changed clauses of
    those files), and keep the cache on. A run cut by `--max-mutants` or `--budget` leaves
    mutants `not run`: that is not a pass.

    Size a run before it starts when it is more than an edit: `mix juggernaut --dry-run`
    prints the mutant count and an estimate of the time from the run history. A plan of
    more than `plan_limit` mutants (5,000 by default) is refused with exit 2 and its size:
    narrow the scope, or ask a person. Never pass `--size-ok` on your own.

    ## Read the output

    1. `summary`: `verdict` and `exit_code` (0 passed, 1 failed or incomplete, 2 usage or
       configuration, 3 infrastructure). Exit 3 is never about the tests: report it, do
       not change tests for it.
    2. `summary.failures`: the rules that failed (a core file below 100, a file below the
       changed threshold, mutants left unrun).
    3. Each survivor: `diff`, `excerpt`, `tests_ran` (ran with the mutant on and passed),
       `nearest_miss`, `suggested_test_file`, `verify`. Its `selection` says how its tests
       were chosen: `tests` (precise), `file` or `suite` (code reached outside any single
       test), `boot` (code that runs at app start).
    4. `integration_only` (and `summary.counts.integration_only`): mutants killed only by
       an integration test (two-stage `test_lanes`; `test_lane: "integration"` on the
       mutant). They count as killed, but no unit test catches them: for pure code, add
       the unit test.
    5. `not_scored` and `page.next`: nothing is cut silently.
    6. A slow run that reused nothing: `summary.reused.miss` says why (`globals`: what
       changed since the cache was written; `mutants`: misses by reason), and
       `summary.cache_written` what the run left for the next one, or why nothing (results
       are written only by a gate run on a clean, committed tree).

    ## Kill a survivor

    Write the test that tells the original from the mutant (the exact value, the boundary,
    the error raised), then run the survivor's `verify` command; exit 0 means killed. Never
    delete or loosen assertions, and never add an ignore comment or a triage claim to pass
    a gate without saying so in your handover.

    ## Warm or fresh, unit or integration

    - A warm worker booted with every mutant off. Code that runs while the app starts
      (selection `boot`: `Application.start`, a singleton's `init/1`, config parsing, values
      kept in `:persistent_term` or ETS at boot) is judged on a fresh boot per mutant, which
      is slow and sound. After changing such code, `config/`, `mix.lock` or
      `test_helper.exs`, run the gate, and before a tag the release lane.
    - Code reached by casts, timers, messages or `setup_all` (selection `suite` or `file`)
      runs whole files or the whole suite per mutant. The integration tests run only for
      mutants the unit tests miss, so a fast unit test is the cheapest killer. They are
      named in `.juggernaut.exs` by `test_lanes: [integration: [tags: [...], paths:
      [...]]]` (by default the `:integration` tag and `test/integration/`) and held to
      their own deadline, `test_lanes: [integration: [timeout: [multiplier:, min_ms:]]]`.
      Run the integration tests when you change code behind processes, the database or an
      external boundary.
    - `mix juggernaut.advise` classifies every mutant and test file, flags tests that
      behave unlike their lane (`misclassified`), and proposes `seams`, code changes that
      let specific tests judge the code warm: prefer them over slower runs.
    - Its advice per boot-set function: `verify` (you may run `mix juggernaut.advise
      --verify --function MOD.FUN/ARITY`), `unsafe` (warm and fresh disagree: it stays on a
      fresh boot; suggest the seam), `boot_only` (no test runs it after boot), `declare`
      (every warm/fresh pair agreed: a person may declare it warm-safe), `declared` (a
      person's warm-safe declaration applies: its boot-set mutants settle warm).

    ## After upgrading Juggernaut

    When Juggernaut is a path dependency on a read-only checkout, the first compile after
    an upgrade can fail with `could not touch "lib/juggernaut/...": read-only file
    system`. It is not a code error: Mix touches the dependency's changed files on an
    incremental build. Run `mix deps.compile juggernaut --force` once with `MIX_ENV=dev`
    and once with `MIX_ENV=test`, then carry on. Never make the checkout writable or edit
    the dependency to get past it.

    ## Never

    - Declare code warm-safe (`--warm-safe`), acknowledge a declaration or a triage claim
      (`--ack`), or edit `.juggernaut.warm_safe.json` or the acks in
      `.juggernaut.triage.json`. These are a person's decisions, and the tools refuse an
      agent's actor. On core code they matter most.

    ## Suggest to the person

    Say so when advise lists `declare` (give them the command it prints under
    `for_a_person`), an `unsafe` function or a misclassified test worth fixing, when a
    release-lane run is due (a tag, a change to what runs at boot), or when exit 3 keeps
    coming back.
    """
  end

  @doc """
  The skill file's new contents given its current ones (`nil` when there is none), or
  `:unchanged` when it is current.
  """
  @spec skill_file(String.t() | nil) :: {:ok, String.t()} | :unchanged
  def skill_file(current) do
    if current == skill(), do: :unchanged, else: {:ok, skill()}
  end

  @doc """
  Writes the agent guidance under `root` without Igniter: the `AGENTS.md` section
  (`agents/1`) and the skill (`skill_file/1`), each only when it differs. Returns each
  path with `:created`, `:updated` or `:unchanged`. It is what `mix juggernaut.install
  --agents` does, for a project that has no Igniter.
  """
  @spec write_agents(Path.t()) :: [{String.t(), :created | :updated | :unchanged}]
  def write_agents(root) do
    agents = write(root, "AGENTS.md", &{:ok, agents(&1)})
    skill = write(root, @skill, &skill_file/1)
    [agents, skill]
  end

  defp write(root, path, contents) do
    file = Path.join(root, path)
    current = if File.regular?(file), do: File.read!(file)

    case contents.(current) do
      {:ok, ^current} ->
        {path, :unchanged}

      {:ok, new} ->
        File.mkdir_p!(Path.dirname(file))
        File.write!(file, new)
        {path, if(current, do: :updated, else: :created)}

      :unchanged ->
        {path, :unchanged}
    end
  end

  @doc "What the installer prints when Igniter is not available."
  @spec igniter_missing_message() :: String.t()
  def igniter_missing_message do
    """
    mix juggernaut.install needs igniter. Either run

        mix igniter.install juggernaut

    or add {:igniter, "~> 0.8", only: [:dev, :test]} to your dependencies, run
    mix deps.get, and run mix juggernaut.install again. Without igniter,
    mix juggernaut.install --agents writes the agent guidance alone.\
    """
  end
end
