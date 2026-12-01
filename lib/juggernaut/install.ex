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

    - Mutation proves the tests, on the decision core and what changed: untouched code is
      not mutated again.
    - Lanes: `mix juggernaut --lane inner` after each edit (changed clauses, advisory, not
      a verdict); `mix juggernaut` (the gate, changed files whole) before handing work
      over; before a tag, `mix juggernaut --lane release` on the core files and the files
      changed since the last tag (nothing reused, every boot-set mutant on a fresh boot).
    - `--full` mutates every file: thousands of mutants and hours. Run it only when a
      person asks, after `--dry-run` has shown its size.
    - Read `summary` first. Each survivor has a diff, the function's source, the tests that
      ran and a `verify` command; `not_scored` lists what could not be judged, with why.
    - Kill a survivor with a test that tells the two versions apart, then run its `verify`
      command (`mix juggernaut.check ID --format agent`; exit 0 is killed).
    - Exit codes: 0 passed, 1 gate failed or incomplete (a capped run is not a pass), 2
      usage or configuration error, 3 infrastructure error (not a verdict: report it, do
      not change tests for it).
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
  The agent skill (`#{@skill}`): how to use Juggernaut fast without losing what it
  proves: which run to make when, how to size it, how to read each result and exit code,
  how to kill survivors, and when a fresh boot or the integration tests are needed. The
  analysis behind it is `docs/agent-guide-analysis.md`. The file is Juggernaut's:
  `mix juggernaut.install --agents` writes it again when it differs.
  """
  @spec skill() :: String.t()
  def skill do
    """
    ---
    name: juggernaut
    description: Mutation testing with Juggernaut in this Elixir project. Use after changing code under the mutated paths, before handing work over, merging or tagging a release, when a mutation run fails, exits 3 or is slow, or when asked about survivors or test strength. Picks the cheapest run that still proves the tests, sizes it before it starts, reads the result and exit code, and kills survivors with tests.
    ---

    <!-- Written by mix juggernaut.install --agents; a later run replaces edits. -->

    # Mutation testing with Juggernaut

    Mutation testing proves the tests are good. Juggernaut makes small changes (mutants) to
    the code and checks that a test fails. A survivor is behaviour no test pins down. Mutate
    the decision core (`core` in `.juggernaut.exs`) and what changed; never mutate untouched
    code again, and never weaken a gate to go green.

    Run every command with `JUGGERNAUT_FORMAT=agent` and `JUGGERNAUT_ACTOR=agent:<your name>`.
    When the project wraps Juggernaut in its own gate (such as `mix gates.mutation`), its
    `AGENTS.md` names the command whose verdict counts: use it for handovers and releases,
    and plain `mix juggernaut` in the edit loop.

    ## Choose the run

    | When | Command | What it proves |
    | --- | --- | --- |
    | after each edit | `mix juggernaut --lane inner` (`--since HEAD`: uncommitted work only) | advisory, not a verdict: the changed clauses, one mutant per line outside core, stops at the first failure, kills not controlled |
    | before handing over or merging | `mix juggernaut` | the gate: every mutant of each file changed against `base`, kills controlled, core survivors re-run on a fresh worker |
    | before a tag | `mix juggernaut --lane release --files <each core file> --files <each file changed since the last tag>` | nothing reused, every boot-set mutant on a fresh boot, warm-safe declarations ignored |
    | only when a person asks | `mix juggernaut --lane release --full` | every file under `paths`: a whole-tree baseline |

    - `--lane release` alone mutates the changed files, not the whole tree:
      `JUGGERNAUT_BASE=<last tag> mix juggernaut --lane release` covers the files changed
      since the tag. `--files` does not apply `exclude`, so leave excluded files out.
    - Hardening one file: `mix juggernaut --lane inner --files lib/x.ex`, then the gate.

    ## Size it before you run it

    `mix juggernaut --dry-run --format agent` with the same scope lists the mutants and
    runs nothing. Every run first pays 20 s to 2 min (compile, pool boot, coverage probe).
    Each mutant then costs about 50 ms of job time when the tests that reach it are known
    (`selection: tests`), 0.4 to 15 s when a test file or the whole suite must run (`file`,
    `suite`), and up to 25 s on a fresh boot (`boot`), shared across up to 8 workers.
    Survivors cost the most: a kill stops at the first failing test, but a survivor runs
    every selected test.

    - In the edit loop, more than a few hundred mutants means the scope is wrong: narrow it
      with `--since HEAD` or `--files`.
    - Over about 5,000 mutants, stop and ask the person, with the count and the files.
      A whole tree of 19,901 mutants ran 64 minutes without finishing.
    - `--budget 10m` and `--max-mutants N` leave the rest `pending`: verdict `incomplete`,
      exit 1, never a pass. Use them to sample, not to finish.
    - `mix juggernaut.profile` shows where the last run's time went.

    ## Keep it fast

    - In a long session keep `mix juggernaut --watch` (the inner lane on every save) or
      `mix juggernaut.server` running; runs attach to its warm pool and skip the pool boot.
    - After adding a test, `mix juggernaut.check ID` re-runs that mutant alone: do not run
      the whole file again for each test.
    - One run at a time per checkout (a lock) and per shared database. A second run exits
      3 with `checkout lock held`: wait. `--force-unlock` only when the holder is gone.
    - The result cache is written only by a gate run on a clean, committed tree. With the
      default `cache_inputs: :tracked`, any change to a tracked file outside the code and
      tests (a `CHANGELOG.md` line included) drops all of it. A dirty tree, the inner lane,
      the release lane and a fresh clone start cold. Commit, then run the gate.
    - Never raise timeouts, cap schedulers, set `ERL_FLAGS`, or narrow `operators` to make
      a run fast or green.

    ## Read the result

    Read `summary.verdict` and `summary.exit_code` first. Precedence is 2, 3, 1, 0: a run
    with a harness error exits 3 even when mutants survived, and lists them.

    | Exit | Means | Do |
    | --- | --- | --- |
    | 0 | passed (the inner lane: an advisory pass only) | still read `new_ignores`, `triage_claims`, `integration_only` and `not_scored`, and report them |
    | 1 | `fail`: `summary.failures` (rule `core`, `changed` or `no_coverage`), or `incomplete`: mutants left `pending` | kill the survivors; re-run an incomplete scope whole or narrower |
    | 2 | usage or configuration error: nothing was scored | fix the command or `.juggernaut.exs` (flags that cannot combine, a base ref that does not resolve, an ignore warning under `strict_ignores`) |
    | 3 | infrastructure or harness error | Exit 3 is never about the tests' strength: read `error.message`, act on it below, report it; never change tests or thresholds for it |

    Exit 3 messages:

    - `checkout lock held by ...`: another run, server or watch. Wait for it.
    - `the coverage probe failed on FILE` or `tests fail with every mutant off`: the suite
      fails with no mutant. Run `mix test FILE` alone; if it fails, the suite is red: fix
      that first. If it passes alone, it is test isolation under Juggernaut: a test that
      runs `ExUnit.run/0` itself (give it its own `ExUnit.configure/1`), loads a file twice
      with `Code.require_file`, makes a named table or process on first use, or reads git
      (the sandbox has no `.git`).
    - `the baseline drifts on a fresh worker`: a test leaves state behind. Make it at test
      boot, or list a supervisor whose state is meant to last in `lasting_supervisors`.
    - `worker N failed to boot (...)` naming `ecto.create` or too many connections: the
      shared database is full.
      Wait, or set `connections: [budget: N]`.
    - `a worker did not boot within`: host load. Run again once when the host is quiet.
    - `harness_error` entries in `not_scored`: a control failed, so a test is flaky or
      depends on order. Report it with the ids.
    - The same exit 3 twice: stop and report it; do not loop.

    ## Kill a survivor

    For each survivor (core first) read `diff`, `excerpt` (the function's source),
    `tests_ran` (ran with the mutant on and passed), `nearest_miss` and
    `suggested_test_file`. Write the test that tells the original from the mutant (the
    exact value, the boundary, the error raised), then run its `verify` command; exit 0
    means killed. Follow `page.next` until `page.more` is 0.

    - `no_coverage`: no test reaches the code. Write one, or the code is dead.
    - `"status": "timeout"` (a survivor under `timeouts: :survived`): often a loop the
      mutant makes unbounded, and load-dependent. Run it once more on a quiet host before
      writing a test for it.
    - `integration_only` (and `summary.counts.integration_only`): killed only by an
      integration test (`test_lane: "integration"` on the mutant). For pure code, add the
      unit test.
    - A mutant no input can tell apart (equivalent): rewrite the code so it cannot arise,
      or give a reason (`# juggernaut:ignore[family] why`, or `mix juggernaut.triage ID
      --equivalent --reason TEXT`), and say so in your handover. A claim on core code needs
      a person's `--ack`.
    - Never delete or loosen an assertion, lower a threshold, or add to `exclude` to pass.

    ## Warm or fresh, unit or integration

    - Code that runs while the app starts (selection `boot`: `Application.start`, a
      singleton's `init/1`, config parsing, values kept in `:persistent_term` or ETS at
      boot) is judged on a fresh boot per mutant, which is slow and sound. After changing
      such code, `config/`, `mix.lock` or `test_helper.exs`, run the gate.
    - Code reached by casts, timers, messages or `setup_all` (selection `suite` or `file`)
      runs whole files or the whole suite per mutant. `mix juggernaut.advise --format
      agent` lists `seams`, code changes that let specific tests judge the code warm, and
      `misclassified` test files: prefer a seam over a slower run.
    - Integration tests run only for the mutants the unit tests miss. They are named by
      `test_lanes: [integration: [tags: [...], paths: [...]]]` in `.juggernaut.exs` (by
      default the `:integration` tag and `test/integration/`).
    - Advise's word per boot-set function: `verify` (you may run `mix juggernaut.advise
      --verify --function MOD.FUN/ARITY`), `unsafe` (it stays on a fresh boot; suggest the
      seam), `boot_only`, `declare` (a person may declare it warm-safe), `declared`.

    ## After upgrading Juggernaut

    When Juggernaut is a path dependency on a read-only checkout, the first compile after
    an upgrade can fail with `could not touch "lib/juggernaut/...": read-only file
    system`. Run `mix deps.compile juggernaut --force` once with `MIX_ENV=dev` and once with
    `MIX_ENV=test`. Never make the checkout writable or edit the dependency to get past it.
    The first run after an upgrade reuses nothing (cached results are keyed on
    Juggernaut's version), so it is slower.

    ## Never

    - Run `--full`, or any whole-tree run, unless a person asked for it.
    - Run two mutation jobs at once on one checkout or one shared database.
    - Take exit 3 as a verdict about the tests, or an inner-lane, `--since` or capped run as
      the gate's verdict.
    - Declare code warm-safe (`--warm-safe`), acknowledge a declaration or a triage claim
      (`--ack`), or edit `.juggernaut.warm_safe.json` or the acks in
      `.juggernaut.triage.json`. These are a person's decisions, and the tools refuse an
      agent's actor.

    ## Hand over

    Report the command, lane and scope, the mutant count, `durations_ms.wall`, the verdict
    and exit code, the survivors you killed and any left (with why), every new ignore or
    triage claim, and what a person must decide: the commands advise lists under
    `for_a_person`, a `declare`, an exit 3 that keeps coming back, a release run that is
    due, or a run too large to make without asking.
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
