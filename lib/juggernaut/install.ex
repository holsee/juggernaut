defmodule Juggernaut.Install do
  @moduledoc """
  The file edits behind `mix juggernaut.install` (design notes §3), as pure functions of
  file contents, so they are tested without Igniter and the installer stays a thin layer
  over them. Each edit detects its own earlier application, which keeps the installer
  idempotent.
  """

  # The Ecto macros whose arguments are a query or schema language, each whole: an entry
  # without positions keeps the arguments in its brackets and still mutates what is piped
  # in, so a piped query keeps every stage as written only when each stage is listed.
  # `limit` and `offset` take ordinary values, which are worth mutating.
  @ecto_raw_calls [
    {Ecto.Query, :from},
    {Ecto.Query, :join},
    {Ecto.Query, :where},
    {Ecto.Query, :or_where},
    {Ecto.Query, :select},
    {Ecto.Query, :select_merge},
    {Ecto.Query, :order_by},
    {Ecto.Query, :group_by},
    {Ecto.Query, :having},
    {Ecto.Query, :or_having},
    {Ecto.Query, :distinct},
    {Ecto.Query, :preload},
    {Ecto.Query, :update},
    {Ecto.Query, :windows},
    {Ecto.Query, :dynamic},
    {Ecto.Schema, :schema},
    {Ecto.Schema, :embedded_schema}
  ]

  @skill ".claude/skills/juggernaut/SKILL.md"
  @skill_source Path.expand("../../skills/juggernaut/SKILL.md", __DIR__)
  @external_resource @skill_source
  @skill_text File.read!(@skill_source)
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
      # A CRLF line keeps its "\r" here; `String.trim/1` drops it.
      |> String.split("\n")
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
      over; before a tag, `JUGGERNAUT_BASE=<last tag> mix juggernaut --lane release
      --core`: the core plus the files changed since the last tag (nothing reused, every
      boot-set mutant on a fresh boot).
    - Size a run first with `--dry-run`. A plan over `plan_limit` (5,000 by default) is
      refused with exit 2: narrow it or ask a person, never pass `--size-ok` yourself.
      `--full` mutates every file: thousands of mutants and hours. Run it only when a
      person asks.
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
  The agent skill installed at `#{@skill}`: how to use Juggernaut fast without losing what
  it proves: which run to make when, how to size it, how to read each result and exit
  code, how to kill survivors, and when a fresh boot or the integration tests are needed.
  The analysis behind it is `docs/agent-guide-analysis.md`.

  Its one source is `skills/juggernaut/SKILL.md` (`skill_source/0`), read when Juggernaut
  compiles and shipped in the Hex package, so `mix juggernaut.install --agents` writes the
  same bytes that `gh skill install holsee/juggernaut juggernaut` installs from the
  repository (which adds only its own tracking metadata to the frontmatter).
  """
  @spec skill() :: String.t()
  def skill, do: @skill_text

  @doc "The skill's source file in Juggernaut's own tree, read at compile time."
  @spec skill_source() :: Path.t()
  def skill_source, do: @skill_source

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
