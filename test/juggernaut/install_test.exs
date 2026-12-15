defmodule Juggernaut.InstallTest do
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Config.Loader
  alias Juggernaut.Install

  defp evaluate(contents) do
    {term, _} = Code.eval_string(contents)
    assert {:ok, opts} = Loader.check(term)
    opts
  end

  describe "config_file/1" do
    test "writes every converted call once, however many there are, and no empty list" do
      raw = for n <- 1..60, do: {Module.concat(["Mod#{n}"]), :fun, 1}
      # Past `inspect`'s default limit (200 items, nested ones included) for each list.
      skip = for n <- 1..100, do: {Module.concat(["Skip#{n}"]), :fun}

      opts = evaluate(Install.config_file(raw_calls: raw ++ raw, skip_calls: skip ++ skip))
      assert opts[:raw_calls] == raw
      assert opts[:skip_calls] == skip

      refute Install.config_file(raw_calls: raw) =~ "skip_calls"
      refute Install.config_file(skip_calls: skip) =~ "raw_calls"
    end

    test "the default file is formatted and loads as a valid config" do
      contents = Install.config_file()
      assert contents == IO.iodata_to_binary(Code.format_string!(contents)) <> "\n"
      opts = evaluate(contents)
      assert opts[:paths] == ["lib"]
      assert opts[:thresholds] == [core: 100, changed: 80, per: :file]
      assert opts[:raw_calls] == []
      refute contents =~ "raw_calls"
    end

    test "an Ecto project gets the compile-time macros as raw calls" do
      opts = evaluate(Install.config_file(ecto?: true))
      assert opts[:raw_calls] == Install.ecto_raw_calls()
    end

    test "the configuration guide's Ecto example lists what the installer writes" do
      guide = File.read!(Path.expand("../../guides/configuration.md", __DIR__))
      [_, example] = Regex.run(~r/## An example\n.*?```elixir\n(.*?)```/s, guide)
      {opts, _binding} = Code.eval_string(example)
      assert opts[:raw_calls] == Install.ecto_raw_calls()
    end

    test "an Ecto project's query macros are raw by position, all but the query they take" do
      raw = Install.ecto_raw_calls()

      for macro <- [:where, :or_where, :select, :order_by, :group_by, :having, :update] do
        assert {Ecto.Query, macro, 2, [1]} in raw
        assert {Ecto.Query, macro, 3, [1, 2]} in raw
        refute {Ecto.Query, macro} in raw
      end

      assert {Ecto.Query, :join, 3, [1, 2]} in raw
      assert {Ecto.Query, :join, 4, [1, 2, 3]} in raw
      assert {Ecto.Query, :join, 5, [1, 2, 3, 4]} in raw
      # Only the macros that take no query are whole.
      whole = for {_module, _fun} = entry <- raw, do: entry

      assert whole == [
               {Ecto.Query, :from},
               {Ecto.Query, :dynamic},
               {Ecto.Schema, :schema},
               {Ecto.Schema, :embedded_schema}
             ]

      # Position 0, the query, is never listed: it is code worth mutating.
      refute Enum.any?(raw, &match?({_module, _fun, _arity, [0 | _rest]}, &1))
      # A limit or an offset is an ordinary value, worth mutating.
      refute Enum.any?(raw, &(elem(&1, 1) in [:limit, :offset]))
    end

    test "converted routes are added without duplicating the Ecto ones" do
      contents =
        Install.config_file(
          ecto?: true,
          raw_calls: [{Ecto.Query, :from}, {Repo, :query, 2}],
          skip_calls: [{Mixpanel, :track, 3}]
        )

      opts = evaluate(contents)
      assert opts[:raw_calls] == Install.ecto_raw_calls() ++ [{Repo, :query, 2}]
      assert opts[:skip_calls] == [{Mixpanel, :track, 3}]
    end

    test "names the integration test lane: :integration, plus the tags found" do
      assert evaluate(Install.config_file())[:test_lanes][:integration][:tags] == [:integration]

      opts = evaluate(Install.config_file(integration_tags: [:db, :external, :integration]))
      assert opts[:test_lanes][:integration][:tags] == [:integration, :db, :external]
      assert opts[:test_lanes][:integration][:paths] == ["test/integration/**"]
    end
  end

  describe "integration_tags/1" do
    test "finds the conventional integration tags a test file sets, in every form" do
      sources = [
        """
        defmodule ATest do
          use ExUnit.Case
          @moduletag :external
          @describetag e2e: true
          @tag :db
          @tag integration: true
        end
        """,
        "@moduletag :db\n@tag :slowish\n@tag capture_log: true\n@tag network: false\n"
      ]

      assert Install.integration_tags(sources) == [:db, :e2e, :external, :integration]
    end

    test "nothing found in tests that set no conventional tag" do
      assert Install.integration_tags([]) == []
      assert Install.integration_tags(["@tag :capture_log\n@moduletag timeout: 1_000\n"]) == []
    end
  end

  describe "gitignore/1" do
    test "appends the run data directory when _build is not ignored" do
      assert Install.gitignore("deps\n") ==
               {:ok, "deps\n\n# Juggernaut run data.\n/_build/juggernaut/\n"}

      assert Install.gitignore("deps") ==
               {:ok, "deps\n\n# Juggernaut run data.\n/_build/juggernaut/\n"}

      assert Install.gitignore("") == {:ok, "\n# Juggernaut run data.\n/_build/juggernaut/\n"}
    end

    test "reads a .gitignore with CRLF line endings" do
      assert Install.gitignore("/deps/\r\n/_build/\r\n") == :unchanged
    end

    test "leaves the file alone when _build or the run data is already ignored" do
      for line <- [
            "/_build/",
            "/_build",
            "_build",
            "_build/",
            "/_build/juggernaut/",
            "  /_build/  "
          ] do
        assert Install.gitignore("deps\n#{line}\n") == :unchanged, line
      end

      {:ok, once} = Install.gitignore("deps\n")
      assert Install.gitignore(once) == :unchanged
    end

    test "a commented or more specific _build line does not count" do
      assert {:ok, _} = Install.gitignore("# /_build/\n")
      assert {:ok, _} = Install.gitignore("/_build/test/\n")
    end
  end

  describe "agents/1" do
    # The sections earlier releases wrote, as they wrote them (HOL-194).
    @written for version <- ~w(0.1.0 0.2.0 0.5.0 0.5.2 0.6.0),
                 do: File.read!("lib/juggernaut/install/sections/#{version}.md")

    # notbrain's AGENTS.md before its 0.5.1 refresh: its own "Time in tests" section
    # inside the markers, above the section 0.2 to 0.4 wrote.
    @notbrain "# notbrain\n\n<!-- usage-rules-end -->\n\n" <>
                "<!-- juggernaut:start -->\n## Time in tests\n\n" <>
                "- Time is data in the core: logic that depends on time takes `now`.\n" <>
                "- No global clock module and no mocking of the clock.\n\n" <>
                String.replace_prefix(
                  File.read!("lib/juggernaut/install/sections/0.2.0.md"),
                  "<!-- juggernaut:start -->\n",
                  ""
                ) <> "\n\n## After\n"

    test "creates, appends and then leaves the current section alone" do
      assert {:ok, created} = Install.agents(nil)
      assert created == Install.agents_section() <> "\n"

      assert {:ok, appended} = Install.agents("# Agents\n\nBe kind.")
      assert appended == "# Agents\n\nBe kind.\n\n" <> Install.agents_section() <> "\n"
      assert Install.agents(appended <> "\nAfter.\n") == {:ok, appended <> "\nAfter.\n"}
    end

    test "a section an earlier release wrote is replaced in place, CRLF or not" do
      for old <- @written, ending <- ["\n", "\r\n"] do
        old = String.replace(old, "\n", ending)
        contents = "# Agents\n\n" <> old <> "\nAfter.\n"

        assert Install.agents(contents) ==
                 {:ok, "# Agents\n\n" <> Install.agents_section() <> "\nAfter.\n"}
      end
    end

    # `mix.exs` holds the last released version until a release commit changes it.
    test "the last release's section is saved once it is not the current one" do
      version = Mix.Project.config()[:version]
      saved = "lib/juggernaut/install/sections"
      texts = for file <- Path.wildcard(saved <> "/*.md"), do: File.read!(file)

      assert Install.agents_section() in texts or File.exists?("#{saved}/#{version}.md"), """
      The AGENTS.md section is not one that #{saved} holds, and neither is #{version}'s.
      Without it, the installer refuses to refresh the section #{version} wrote. Save the
      text v#{version} writes (`Juggernaut.Install.agents_section/0` at that tag, with no
      newline at the end) as #{saved}/#{version}.md. In the commit that releases
      #{version}, that is the current text.
      """
    end

    test "only the first marked section is replaced; text after it is kept" do
      [old | _] = @written
      contents = old <> "\nmiddle\n<!-- juggernaut:end -->\ntail\n"

      assert {:ok, updated} = Install.agents(contents)

      assert updated ==
               Install.agents_section() <> "\nmiddle\n<!-- juggernaut:end -->\ntail\n"

      assert Install.agents(updated) == {:ok, updated}
    end

    test "text the installer did not write inside the markers is never deleted" do
      assert Install.agents(@notbrain) ==
               {:error,
                {:edited,
                 [
                   "## Time in tests",
                   "- Time is data in the core: logic that depends on time takes `now`.",
                   "- No global clock module and no mocking of the clock."
                 ]}}

      edited = String.replace(Install.agents_section(), "never an agent", "OLD TEXT")
      assert {:error, {:edited, [line]}} = Install.agents("# Agents\n\n" <> edited <> "\n")
      assert line =~ "OLD TEXT"
    end

    test "a start marker without an end marker deletes nothing after it" do
      broken =
        "# Agents\n\n<!-- juggernaut:start -->\n## Mutation testing (Juggernaut)\n\n" <>
          "## My own rules\n- keep them\n"

      assert Install.agents(broken) == {:error, {:unterminated, 3, 4}}
    end

    test "a refusal says what it kept, why, and what to do" do
      edited = Install.agents_refusal({:edited, ["## Time in tests", "- mine"]})
      assert String.starts_with?(edited, "not changed. ")
      assert edited =~ "text the installer did not write"
      assert edited =~ "\n    ## Time in tests\n    - mine\n"
      assert edited =~ "move it outside the markers"
      assert edited =~ "mix juggernaut.install --agents"

      unterminated = Install.agents_refusal({:unterminated, 3, 4})
      assert String.starts_with?(unterminated, "not changed. ")
      assert unterminated =~ "<!-- juggernaut:start --> on line 3"
      assert unterminated =~ "no <!-- juggernaut:end --> after it"
      assert unterminated =~ "the 4 lines after it"
    end

    # L2 of the 0.5.2 review: an edit that only removes or reorders lines of a section
    # Juggernaut wrote has no line of the project's own, so the refusal names what the
    # edit took out, which a refresh would put back.
    test "a copy of its own section with lines removed or reordered names what it lacks" do
      lines = String.split(Install.agents_section(), "\n")
      removed = lines |> List.delete_at(3) |> Enum.join("\n")

      assert Install.agents("# Agents\n\n" <> removed <> "\n") ==
               {:error, {:edited_copy, ["## Mutation testing (Juggernaut)"]}}

      swapped =
        lines |> List.replace_at(5, Enum.at(lines, 6)) |> List.replace_at(6, Enum.at(lines, 5))

      assert Install.agents("# Agents\n\n" <> Enum.join(swapped, "\n") <> "\n") ==
               {:error, {:edited_copy, []}}
    end

    test "the refusal of an edited copy names the lines it lacks, or the reordering" do
      assert Install.agents_refusal({:edited_copy, ["## Mutation testing (Juggernaut)", "- a"]}) ==
               """
               not changed. Its Juggernaut section, between <!-- juggernaut:start --> and \
               <!-- juggernaut:end -->, is an edited copy of one the installer wrote, \
               without these lines of it:

                   ## Mutation testing (Juggernaut)
                   - a

               A refresh would put them back, undoing the edit. To take this release's \
               section, delete the section, markers and all, then run \
               mix juggernaut.install --agents again.\
               """

      assert Install.agents_refusal({:edited_copy, []}) ==
               "not changed. Its Juggernaut section, between <!-- juggernaut:start --> and " <>
                 "<!-- juggernaut:end -->, is an edited copy of one the installer wrote, " <>
                 "with its lines in another order. A refresh would put them back in order, " <>
                 "undoing the edit. To take this release's section, delete the section, " <>
                 "markers and all, then run mix juggernaut.install --agents again."
    end

    # An edit of Juggernaut's own lines is to be deleted with its markers: deleting only
    # the edited line would leave an edited copy, refused in turn.
    test "the refusal of an edited section says to delete an edit of Juggernaut's own whole" do
      edited = Install.agents_refusal({:edited, ["- mine"]})
      assert edited =~ "if it is an edit of Juggernaut's own, delete the section, markers and all"
    end

    test "the section says that it is rewritten and where a project's own text goes" do
      assert Install.agents_section() =~
               "<!-- juggernaut:start -->\n<!-- Written by `mix juggernaut.install --agents`"

      assert Install.agents_section() =~ "put your own text outside these markers"
    end

    test "the section tells agents the runs, the scope, the exit codes and never to ack" do
      section = Install.agents_section()
      assert section =~ "<!-- juggernaut:start -->"
      assert String.ends_with?(section, "<!-- juggernaut:end -->")
      assert section =~ "mix juggernaut --lane inner"
      assert section =~ "mix juggernaut --lane release"
      assert section =~ "changed since the last tag"
      assert section =~ "the core plus the clauses changed since the last tag"
      assert section =~ "never pass `--size-ok` yourself"
      assert section =~ "`--full` mutates every file"
      assert section =~ "Size a run first with `--dry-run`"
      assert section =~ "a capped run is not a pass"
      assert section =~ "mix juggernaut.advise --format agent"
      assert section =~ Install.skill_path()
      assert section =~ "mix juggernaut.check ID --format agent"
      assert section =~ "3 infrastructure error"
      assert section =~ "never an agent, acknowledges"
    end

    # `mix juggernaut.check` exits 0 for a mutant that is not scored (`compile_error`, an
    # ignored or equivalent one) and 1 for one it could not decide.
    test "the section and the skill say what a check's exit codes mean" do
      for {name, text} <- [section: Install.agents_section(), skill: Install.skill()] do
        text = String.replace(text, ~r/\s+/, " ")
        assert text =~ "exit 0: killed, or not scored", "#{name}"
        assert text =~ "1: survived, or not decided", "#{name}"
      end
    end

    # HOL-196: the section, the skill and the README give one release command, the
    # scoped one, and name the wider form with its tradeoff, so they cannot drift apart.
    test "the section, the skill and the README give the same release command" do
      for {name, text} <- [
            section: Install.agents_section(),
            skill: Install.skill(),
            readme: File.read!("README.md")
          ] do
        text = String.replace(text, ~r/\s+/, " ")
        assert text =~ "before a tag", "#{name}"
        assert text =~ "`mix juggernaut --lane release --core --since <last tag>`", "#{name}"

        assert text =~ "`JUGGERNAUT_BASE=<last tag> mix juggernaut --lane release --core`",
               "#{name}"

        assert text =~ "weakened test", "#{name}"
        refute text =~ ~r/before a tag, run `JUGGERNAUT_BASE/, "#{name}"
      end
    end
  end

  describe "skill/0" do
    test "a skill file with its name and when to use it, then the body" do
      skill = Install.skill()
      assert Install.skill_path() == ".claude/skills/juggernaut/SKILL.md"
      assert ["", frontmatter, body] = String.split(skill, "---\n", parts: 3)
      assert frontmatter =~ ~r/^name: juggernaut$/m
      assert frontmatter =~ ~r/^description: Mutation testing with Juggernaut/m
      assert body =~ "mix juggernaut.install --agents"
      assert body =~ "gh skill update"
    end

    test "is the repository's skills/juggernaut/SKILL.md, byte for byte" do
      assert Install.skill_source() == Path.expand("skills/juggernaut/SKILL.md")
      assert Install.skill() == File.read!("skills/juggernaut/SKILL.md")
    end

    # The rules `gh skill publish` checks (agentskills.io/specification).
    test "meets the Agent Skills specification" do
      assert ["", frontmatter, _body] = String.split(Install.skill(), "---\n", parts: 3)

      fields =
        for [key, value] <-
              Regex.scan(~r/^([a-z-]+):\s*(.*)$/m, frontmatter, capture: :all_but_first),
            into: %{},
            do: {key, value}

      assert fields["name"] == Path.basename(Path.dirname(Install.skill_source()))
      assert fields["name"] =~ ~r/\A[a-z0-9]+(-[a-z0-9]+)*\z/
      assert String.length(fields["name"]) <= 64
      assert fields["description"] != ""
      assert String.length(fields["description"]) <= 1024
      refute frontmatter =~ "github-"

      if tools = fields["allowed-tools"],
        do: assert(tools != "" and not String.starts_with?(tools, "["))
    end

    # `gh skill install` writes the frontmatter back with its keys sorted and no blank line
    # after it, plus its own `metadata`. Written the same way, the two installs differ only
    # by that metadata.
    test "is written as gh skill install writes it back" do
      assert ["", frontmatter, body] = String.split(Install.skill(), "---\n", parts: 3)

      keys =
        for [key] <- Regex.scan(~r/^([a-z-]+):/m, frontmatter, capture: :all_but_first), do: key

      assert keys == Enum.sort(keys)
      refute String.starts_with?(body, "\n")
    end

    test "is in the Hex package, so a project that installs juggernaut can compile it" do
      files = Mix.Project.config()[:package][:files]
      source = Path.relative_to(Install.skill_source(), File.cwd!())

      assert Enum.any?(files, &(source == &1 or String.starts_with?(source, &1 <> "/"))),
             inspect(files)
    end

    test "it teaches the runs, sizing, the output, warm or fresh, and what an agent never does" do
      skill = Install.skill()

      for text <- [
            "--lane inner",
            "before handing over or merging",
            "before a tag",
            "--lane release --core",
            "--since REF --files PATH",
            "only when a person asks",
            "--dry-run --format agent",
            "`--size-ok` on your own",
            "never a pass",
            "checkout lock held",
            "cache_inputs: :tracked",
            "read it but never write it",
            "summary.reused.miss.globals",
            "summary.cache_written",
            "`kind: error`",
            "`error.category` and `error.retry`",
            "`category: <category>; a retry can",
            "`retry: false`: it fails again until the cause is",
            "`summary.error` (`category`, `retry`, `message`)",
            "(a test fails without the mutant on a fresh worker",
            "verdict `error`",
            "mix juggernaut.check ID",
            "never change tests or thresholds",
            "## Hand over",
            "`--output PATH` and name the",
            "replacing whatever an earlier run",
            "an empty file, or",
            "| 143, 131 | stopped from outside",
            "durations_ms.wall",
            "JUGGERNAUT_ACTOR=agent:",
            "Exit 3 is never about the tests",
            "selection",
            "test_lanes: [integration: [tags: [...], paths:",
            "integration_only",
            "fresh boot",
            "mix juggernaut.advise",
            "--verify",
            "seams",
            "misclassified",
            "for_a_person",
            "## After upgrading Juggernaut",
            "read-only file",
            "mix deps.compile juggernaut --force",
            "## Tests that run git",
            "GIT_CEILING_DIRECTORIES",
            "`@tag :tmp_dir`",
            "GIT_DISCOVERY_ACROSS_FILESYSTEM"
          ] do
        assert skill =~ text, text
      end

      [_before, never] = String.split(skill, "## Never")
      assert never =~ "--warm-safe" and never =~ "--ack"
      assert never =~ ".juggernaut.warm_safe.json"
      assert never =~ "Run `--full`"
      assert never =~ "two mutation jobs at once"
    end

    test "skill_file/1 writes the skill when it is missing or differs, else nothing" do
      assert Install.skill_file(nil) == {:ok, Install.skill()}
      assert Install.skill_file("edited") == {:ok, Install.skill()}
      assert Install.skill_file(Install.skill()) == :unchanged
    end
  end

  test "the Igniter-missing message names both ways to install, and --agents alone" do
    message = Install.igniter_missing_message()
    assert message =~ "mix igniter.install juggernaut"
    assert message =~ ~s({:igniter, "~> 0.8")
    assert message =~ "mix juggernaut.install --agents writes the agent guidance alone"
  end

  describe "write_agents/1" do
    @describetag :tmp

    test "creates both files, changes nothing the second time, and puts an edit back",
         %{tmp_dir: root} do
      skill = Path.join(root, Install.skill_path())

      assert Install.write_agents(root) == [
               {"AGENTS.md", :created},
               {Install.skill_path(), :created}
             ]

      assert File.read!(Path.join(root, "AGENTS.md")) == Install.agents_section() <> "\n"
      assert File.read!(skill) == Install.skill()

      assert Install.write_agents(root) == [
               {"AGENTS.md", :unchanged},
               {Install.skill_path(), :unchanged}
             ]

      File.write!(skill, "edited")
      File.write!(Path.join(root, "AGENTS.md"), "# Agents\n")

      assert Install.write_agents(root) == [
               {"AGENTS.md", :updated},
               {Install.skill_path(), :updated}
             ]

      assert File.read!(Path.join(root, "AGENTS.md")) ==
               "# Agents\n\n" <> Install.agents_section() <> "\n"

      assert File.read!(skill) == Install.skill()
      assert File.read!(skill) == File.read!("skills/juggernaut/SKILL.md")
    end

    test "refuses an edited or unterminated section and leaves the file as it was",
         %{tmp_dir: root} do
      agents = Path.join(root, "AGENTS.md")

      for contents <- [
            "# Agents\n\n<!-- juggernaut:start -->\nmine\n<!-- juggernaut:end -->\n",
            "# Agents\n\n<!-- juggernaut:start -->\nmine\n"
          ] do
        File.write!(agents, contents)

        assert [{"AGENTS.md", {:refused, refusal}}, {skill, _written}] =
                 Install.write_agents(root)

        assert refusal in [{:edited, ["mine"]}, {:unterminated, 3, 1}]
        assert skill == Install.skill_path()
        assert File.read!(agents) == contents
      end
    end
  end

  # L1 of the 0.5.2 review: with Igniter, a refused AGENTS.md is a warning, which exits 0,
  # so the install task checks the file once Igniter is done and exits 2 when it is refused.
  describe "halt_if_refused/2" do
    @describetag :tmp

    test "exits 2 with a line when AGENTS.md is refused, else returns :ok", %{tmp_dir: root} do
      agents = Path.join(root, "AGENTS.md")
      assert Install.halt_if_refused(root, Mix.Shell.Process) == :ok

      File.write!(agents, Install.agents_section() <> "\n")
      assert Install.halt_if_refused(root, Mix.Shell.Process) == :ok
      refute_received {:mix_shell, _, _}

      File.write!(
        agents,
        "# Agents\n\n<!-- juggernaut:start -->\nmine\n<!-- juggernaut:end -->\n"
      )

      assert catch_exit(Install.halt_if_refused(root, Mix.Shell.Process)) == {:shutdown, 2}
      assert_received {:mix_shell, :error, [message]}

      assert message ==
               "AGENTS.md: not changed (see the warning above), so the install exits 2"
    end
  end
end
