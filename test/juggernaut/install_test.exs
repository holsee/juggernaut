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

    test "an Ecto project's piped query macros are raw too, each whole" do
      raw = Install.ecto_raw_calls()

      for macro <- [:from, :join, :where, :or_where, :select, :order_by, :group_by, :having],
          do: assert({Ecto.Query, macro} in raw)

      assert {Ecto.Schema, :schema} in raw and {Ecto.Schema, :embedded_schema} in raw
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
    test "creates, appends and then replaces the marked section in place" do
      created = Install.agents(nil)
      assert created == Install.agents_section() <> "\n"

      appended = Install.agents("# Agents\n\nBe kind.")
      assert appended == "# Agents\n\nBe kind.\n\n" <> Install.agents_section() <> "\n"

      edited = String.replace(appended, "never an agent, acknowledges", "OLD TEXT")
      replaced = Install.agents(edited <> "\nAfter.\n")
      assert replaced == appended <> "\nAfter.\n"
      assert Install.agents(replaced) == replaced
    end

    test "a start marker without an end marker is completed once, then left alone" do
      broken = "# Agents\n\n<!-- juggernaut:start -->\n## Mutation testing (Juggernaut)\n"
      fixed = Install.agents(broken)
      assert fixed == "# Agents\n\n" <> Install.agents_section() <> "\n"
      assert Install.agents(fixed) == fixed
    end

    test "only the first marked section is replaced; text after it is kept" do
      contents =
        "<!-- juggernaut:start -->\nold\n<!-- juggernaut:end -->\nmiddle\n" <>
          "<!-- juggernaut:end -->\ntail\n"

      updated = Install.agents(contents)

      assert updated ==
               Install.agents_section() <> "\nmiddle\n<!-- juggernaut:end -->\ntail\n"

      assert Install.agents(updated) == updated
    end

    test "the section tells agents the runs, the scope, the exit codes and never to ack" do
      section = Install.agents_section()
      assert section =~ "<!-- juggernaut:start -->"
      assert String.ends_with?(section, "<!-- juggernaut:end -->")
      assert section =~ "mix juggernaut --lane inner"
      assert section =~ "mix juggernaut --lane release"
      assert section =~ "changed since the last tag"
      assert section =~ "--core`: the core plus the files changed since the last tag"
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

      assert File.read!(Path.join(root, "AGENTS.md")) == Install.agents(nil)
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

      assert File.read!(Path.join(root, "AGENTS.md")) == Install.agents("# Agents\n")
      assert File.read!(skill) == Install.skill()
      assert File.read!(skill) == File.read!("skills/juggernaut/SKILL.md")
    end
  end
end
