defmodule Juggernaut.Install do
  @moduledoc """
  The file edits behind `mix juggernaut.install` (design notes §3), as pure functions of
  file contents, so they are tested without Igniter and the installer stays a thin layer
  over them. Each edit detects its own earlier application, which keeps the installer
  idempotent.
  """

  # The Ecto macros whose arguments are a query or schema language. A query macro lists
  # every position but 0, the query it is given, which is code worth mutating in either
  # form: piped in (`base(shop) |> where(...)`) or in the brackets (`where(base(shop),
  # ...)`). `from` and `dynamic` take no query and are whole, as are the schema macros.
  # `limit` and `offset` take ordinary values, which are worth mutating.
  @query_macros ~w(where or_where select select_merge order_by group_by having or_having
                   distinct preload update windows)a
  @ecto_raw_calls [{Ecto.Query, :from}] ++
                    for(
                      arity <- 3..5,
                      do: {Ecto.Query, :join, arity, Enum.to_list(1..(arity - 1))}
                    ) ++
                    for(
                      macro <- @query_macros,
                      {arity, positions} <- [{2, [1]}, {3, [1, 2]}],
                      do: {Ecto.Query, macro, arity, positions}
                    ) ++
                    [
                      {Ecto.Query, :dynamic},
                      {Ecto.Schema, :schema},
                      {Ecto.Schema, :embedded_schema}
                    ]

  alias Juggernaut.CLI.ExitCode

  @skill ".claude/skills/juggernaut/SKILL.md"
  @skill_source Path.expand("../../skills/juggernaut/SKILL.md", __DIR__)
  @external_resource @skill_source
  @skill_text File.read!(@skill_source)
  @start "<!-- juggernaut:start -->"
  @stop "<!-- juggernaut:end -->"

  # The `AGENTS.md` sections earlier releases wrote, byte for byte, each named after a
  # release that wrote it: a refresh replaces one of these, and refuses any other text
  # between the markers (HOL-194). Add the current section here in the commit that releases
  # it (`install_test.exs` fails without it); a file added here needs this module compiled
  # again.
  @written_sources Path.wildcard(Path.expand("install/sections/*.md", __DIR__))
  for source <- @written_sources, do: @external_resource(source)
  @written_sections Enum.map(@written_sources, &File.read!/1)

  @typedoc """
  Why `agents/1` left `AGENTS.md` alone: the lines between the markers that no section of
  Juggernaut's has; for an edited copy of one of its sections (lines removed or
  reordered, none added), the lines of that section it lacks; or the start marker's line
  and the number of lines after it when no end marker follows it.
  """
  @type agents_refusal ::
          {:edited, [String.t(), ...]}
          | {:edited_copy, [String.t()]}
          | {:unterminated, pos_integer(), non_neg_integer()}

  @take_refresh "undoing the edit. To take this release's section, delete the section, " <>
                  "markers and all, then run mix juggernaut.install --agents again."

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
  `AGENTS.md` with the Juggernaut section, or why it was left alone. The section is
  replaced in place, from its start marker to the first end marker after it, only when
  that region is a section Juggernaut wrote (this release's or an earlier one's, with LF
  or CRLF line endings); it is appended when there is no start marker, and it is the
  whole file when there is none (`nil`).

  It never deletes text it did not write (HOL-194): a region that holds other text gives
  `{:error, {:edited, lines}}`, with the lines no section of Juggernaut's has; a region
  that is a section of Juggernaut's with lines removed or reordered gives
  `{:error, {:edited_copy, lacking}}`, with the lines of that section it lacks; and a start
  marker with no end marker after it gives `{:error, {:unterminated, line, after}}`, with
  the start marker's line and the number of lines after it. `agents_refusal/1` says it.
  """
  @spec agents(String.t() | nil) :: {:ok, String.t()} | {:error, agents_refusal()}
  def agents(nil), do: {:ok, agents_section() <> "\n"}

  def agents(contents) do
    case :binary.split(contents, @start) do
      [before, rest] -> replace(before, rest)
      [_none] -> {:ok, ensure_newline(contents) <> "\n" <> agents_section() <> "\n"}
    end
  end

  defp replace(before, rest) do
    case :binary.split(rest, @stop) do
      [old, tail] -> replace(before, @start <> old <> @stop, tail)
      [unterminated] -> {:error, {:unterminated, lines(before), lines_after(unterminated)}}
    end
  end

  defp replace(before, old, tail) do
    old = String.replace(old, "\r\n", "\n")

    if old in written_sections(),
      do: {:ok, before <> agents_section() <> tail},
      else: {:error, edited(old)}
  end

  # Why `old`, no section Juggernaut wrote, is refused: the lines no such section has, or,
  # with none, the lines of the nearest one it lacks.
  defp edited(old) do
    known = written_sections() |> Enum.flat_map(&String.split(&1, "\n")) |> MapSet.new()

    # Every written section has a blank line, so a blank line is never listed.
    case for line <- String.split(old, "\n"), line not in known, do: line do
      [] -> {:edited_copy, lacking(old)}
      lines -> {:edited, lines}
    end
  end

  # The lines of the written section nearest `old` (the one it lacks fewest lines of) that
  # `old` lacks: none when its lines are only reordered.
  defp lacking(old) do
    have = old |> String.split("\n") |> MapSet.new()

    written_sections()
    |> Enum.map(fn section ->
      for line <- String.split(section, "\n"), line not in have, do: line
    end)
    |> Enum.min_by(&length/1)
  end

  # The number of the line `text` ends on: one more than its newlines.
  defp lines(text), do: length(:binary.matches(text, "\n")) + 1

  # The number of lines after the one `text` starts on, a last empty one not counted.
  defp lines_after(text) do
    [_rest_of_line | after_it] = String.split(text, "\n")
    after_it |> Enum.reverse() |> Enum.drop_while(&(&1 == "")) |> length()
  end

  defp ensure_newline(""), do: ""

  defp ensure_newline(contents) do
    if String.ends_with?(contents, "\n"), do: contents, else: contents <> "\n"
  end

  @doc """
  What `mix juggernaut.install --agents` prints after `AGENTS.md: ` when `agents/1` leaves
  the file alone.
  """
  @spec agents_refusal(agents_refusal()) :: String.t()
  def agents_refusal({:edited, lines}) do
    """
    not changed. Its Juggernaut section, between #{@start} and #{@stop}, \
    holds text the installer did not write, which a refresh would delete:

    #{Enum.map_join(lines, "\n", &("    " <> &1))}

    Keep that text: move it outside the markers (or, if it is an edit of Juggernaut's \
    own, delete the section, markers and all), then run mix juggernaut.install --agents \
    again.\
    """
  end

  def agents_refusal({:edited_copy, []}) do
    """
    not changed. Its Juggernaut section, between #{@start} and #{@stop}, is an edited \
    copy of one the installer wrote, with its lines in another order. A refresh would put \
    them back in order, #{@take_refresh}\
    """
  end

  def agents_refusal({:edited_copy, lacking}) do
    """
    not changed. Its Juggernaut section, between #{@start} and #{@stop}, is an edited \
    copy of one the installer wrote, without these lines of it:

    #{Enum.map_join(lacking, "\n", &("    " <> &1))}

    A refresh would put them back, #{@take_refresh}\
    """
  end

  def agents_refusal({:unterminated, line, count}) do
    """
    not changed. #{@start} on line #{line} has no #{@stop} after it, so where \
    the Juggernaut section ends is unknown, and a refresh could delete the #{count} lines \
    after it. Put #{@stop} back where the section ends, then run \
    mix juggernaut.install --agents again.\
    """
  end

  # Every section Juggernaut has written: this release's, then each earlier one's.
  defp written_sections, do: [agents_section() | @written_sections]
  @doc "The marked `AGENTS.md` section."
  @spec agents_section() :: String.t()
  def agents_section do
    """
    #{@start}
    <!-- Written by `mix juggernaut.install --agents`, which rewrites everything between
    these markers: put your own text outside these markers. -->
    ## Mutation testing (Juggernaut)

    Set `JUGGERNAUT_FORMAT=agent` and `JUGGERNAUT_ACTOR=agent:<name>`. The skill in
    `#{@skill}` has the detail.

    - Mutation proves the tests, on the decision core and what changed: untouched code is
      not mutated again.
    - Lanes: `mix juggernaut --lane inner` after each edit (changed clauses, advisory, not
      a verdict); `mix juggernaut` (the gate, changed files whole) before handing work
      over; before a tag, `mix juggernaut --lane release --core --since <last tag>`:
      the core plus the clauses changed since the last tag (nothing reused, every
      boot-set mutant on a fresh boot). It does not follow a weakened test: the wider
      `JUGGERNAUT_BASE=<last tag> mix juggernaut --lane release --core` takes the changed
      files whole and the code changed tests cover, at more mutants.
    - Stop the server (`mix juggernaut.server --stop`) before any verdict run (the gate
      before handing work over, the release lane before a tag, `--no-cache`): a run on a
      server pool reused from an earlier request is for the edit loop, not a verdict.
    - Size a run first with `--dry-run`. A plan over `plan_limit` (5,000 by default) is
      refused with exit 2: narrow it or ask a person, never pass `--size-ok` yourself.
      `--full` mutates every file: thousands of mutants and hours. Run it only when a
      person asks.
    - Read `summary` first. Each survivor has a diff, the function's source, the tests that
      ran and a `verify` command; `not_scored` lists what could not be judged, with why.
      `invalid_mutants` lists the mutants the build could not include. One whose `cause`
      is `rejected` inside a macro's own language (an Ecto query) means that macro belongs
      in `raw_calls` in `.juggernaut.exs`; in plain Elixir, report it as a Juggernaut bug.
      `limit` is a known limit. Neither is a survivor to kill, nor changes the exit code.
    - Kill a survivor with a test that tells the two versions apart, then run its `verify`
      command (`mix juggernaut.check ID --format agent`). Its exit 0: killed, or not
      scored (its `status` says which); 1: survived, or not decided (read its `reason`).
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
  path with `:created`, `:updated` or `:unchanged`, or `{:refused, refusal}` for an
  `AGENTS.md` that `agents/1` leaves alone (the file is not written). It is what `mix
  juggernaut.install --agents` does, for a project that has no Igniter.
  """
  @spec write_agents(Path.t()) :: [
          {String.t(), :created | :updated | :unchanged | {:refused, agents_refusal()}}
        ]
  def write_agents(root) do
    agents = write(root, "AGENTS.md", &agents/1)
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

      {:error, refusal} ->
        {path, {:refused, refusal}}
    end
  end

  @doc """
  Exits 2, saying so through `shell`, when `agents/1` refuses the `AGENTS.md` under
  `root`; `:ok` otherwise. With Igniter the refusal is a warning (an issue would stop the
  other files being written), and Igniter exits 0 on a warning, so the installer calls
  this once Igniter is done.
  """
  @spec halt_if_refused(Path.t(), module()) :: :ok | no_return()
  def halt_if_refused(root, shell) do
    file = Path.join(root, "AGENTS.md")

    case agents(if File.regular?(file), do: File.read!(file)) do
      {:ok, _contents} ->
        :ok

      {:error, _refusal} ->
        shell.error("AGENTS.md: not changed (see the warning above), so the install exits 2")
        ExitCode.halt(2)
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
