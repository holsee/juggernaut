defmodule Juggernaut.Ignore.AddedTest do
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Ignore
  alias Juggernaut.Ignore.Added
  alias Juggernaut.Mutator
  alias Juggernaut.Plan.Git

  @prefixes ["juggernaut:ignore", "mutare:ignore"]

  defp parsed(source) do
    {:ok, _quoted, comments} = Code.string_to_quoted_with_comments(source)
    lines = String.split(source, "\n")
    {lines, Ignore.parse(lines, comments, @prefixes).directives}
  end

  # The comment lines of `now` whose directives are new against `was`.
  defp added(was, now),
    do: now |> parsed() |> Added.added(parsed(was)) |> Enum.map(& &1.comment_line)

  describe "added/2, a comment for one line" do
    test "one that was there is not new, wherever the edits around it moved it" do
      was = """
      f(1)
      # juggernaut:ignore same
      g(2)
      """

      assert added(was, was) == []
      assert added(was, "h(0)\nh(1)\n\n" <> was) == []
      # Only its place on the line, its reason or its prefix changed.
      assert added(was, "f(1)\n# juggernaut:ignore another reason\n  g(2)\n") == []
      assert added(was, "f(1)\n# mutare:ignore\ng(2)\n") == []
    end

    test "one at the end of its line is the same comment whatever its reason, prefix or spacing" do
      was = "f(1)\ng(2) # juggernaut:ignore why\nh(3)\n"

      assert added(was, "f(1)\ng(2) # juggernaut:ignore another reason\nh(3)\n") == []
      assert added(was, "f(1)\ng(2) # mutare:ignore why\nh(3)\n") == []
      assert added(was, "f(1)\ng(2)   #juggernaut:ignore why\nh(3)\n") == []
      assert added(was, "f(1)\ng(2) # juggernaut:ignore[integer] why\nh(3)\n") == []
      # Wider, or on other code, it is new.
      assert added(
               "f(1)\ng(2) # juggernaut:ignore[integer] why\n",
               "f(1)\ng(2) # juggernaut:ignore why\n"
             ) == [2]

      assert added(was, "f(1)\ng(3) # juggernaut:ignore why\nh(3)\n") == [2]
      # A "#" in the code before it is kept.
      assert added(~s[f("#1")\n], ~s[f("#1") # juggernaut:ignore why\n]) == [1]
      # The comment is cut at its own "#", not at the first or the last one before it.
      assert added(
               ~S[log("#{a} x") # juggernaut:ignore why] <> "\n",
               ~S[log("#{b} x") # juggernaut:ignore why] <> "\n"
             ) == [1]
    end

    test "one at the end of its line is found where it starts, not by its prefix's text" do
      # The prefix in a string before it: an edit of the code is still seen.
      assert added(
               ~S[f(1)] <> "\n" <> ~S[log("# juggernaut:ignore #{a}") # juggernaut:ignore why],
               ~S[f(1)] <> "\n" <> ~S[log("# juggernaut:ignore #{b}") # juggernaut:ignore why]
             ) == [2]

      # The prefix in a string with no "#" before it: a reworded reason is still not new.
      assert added(
               ~s[f(1)\nlog("juggernaut:ignore", 1) # juggernaut:ignore why\n],
               ~s[f(1)\nlog("juggernaut:ignore", 1) # juggernaut:ignore another\n]
             ) == []

      # Characters of more than one byte or code point before it: in a string the parser
      # counts graphemes (an "e" with a combining accent, a flag).
      for code <- [~s[f("é #ü")], ~s[f("é #ü")], ~s[f("🇬🇧 #ü")]] do
        was = code <> " # juggernaut:ignore why\n"
        assert added(was, code <> " # mutare:ignore\n") == [], code
        assert added(was, String.replace(code, "ü", "ö") <> " # mutare:ignore\n") == [1], code
      end

      # After an identifier it counts code points, so the column misses the "#": the line
      # is kept whole, and an edit of its code is still seen.
      assert added("नमस्ते = 1 # juggernaut:ignore why\n", "नमस्ते = 2 # juggernaut:ignore why\n") ==
               [1]
    end

    test "one written since is new" do
      assert added("f(1)\ng(2)\n", "f(1)\n# juggernaut:ignore why\ng(2)\n") == [2]
      assert added("f(1)\ng(2)\n", "f(1) # juggernaut:ignore why\ng(2)\n") == [1]
    end

    test "one moved to another line is new, also when the lines read the same" do
      was = "f(1) # juggernaut:ignore why\nx = 1\nf(1)\n"
      assert added(was, "f(1)\nx = 1\n# juggernaut:ignore why\nf(1)\n") == [3]
    end

    test "in a file rewritten past the diff limit, only lines found once in each pair" do
      body = fn tag -> Enum.map_join(1..700, "\n", &"v#{tag}_#{&1} = #{&1}") end

      was =
        "keep = 1 # juggernaut:ignore why\n" <>
          "# juggernaut:ignore why\nsame = 2\nsame = 2\n" <> body.("a") <> "\nlast = 3\n"

      now =
        body.("b") <>
          "\nsame = 2\n# juggernaut:ignore why\nsame = 2\nlast = 3 # juggernaut:ignore why\n" <>
          "keep = 1 # juggernaut:ignore why\n"

      # `keep` moved but is the one line of that text in each; `same` is two lines.
      assert added(was, now) == [702, 704]
    end

    test "one whose line was edited covers code it did not cover" do
      was = "# juggernaut:ignore why\nf(1)\n"
      assert added(was, "# juggernaut:ignore why\nf(2)\n") == [1]
    end

    test "one that covers no code, or whose filter names nothing, ignores nothing" do
      assert added("f(1)\n", "f(1)\n# juggernaut:ignore why\n\ng(2)\n") == []
      assert added("f(1)\n", "# juggernaut:ignore[nonsense] why\nf(1)\n") == []
    end
  end

  describe "added/2, filters" do
    test "a wider filter is new, a narrower one is not" do
      one = "# juggernaut:ignore[integer:zero] why\nf(1)\n"
      family = "# juggernaut:ignore[integer] why\nf(1)\n"
      two = "# juggernaut:ignore[integer, string] why\nf(1)\n"
      every = "# juggernaut:ignore why\nf(1)\n"

      assert added(one, family) == [1]
      assert added(family, two) == [1]
      assert added(two, every) == [1]
      assert added(every, two) == []
      assert added(two, family) == []
      assert added(family, one) == []
    end

    test "what two comments covered, one comment may cover" do
      was = """
      # juggernaut:ignore[integer] why
      # juggernaut:ignore[string] why
      f(1)
      """

      assert added(was, "# juggernaut:ignore[string, integer] why\nf(1)\n") == []
      assert added(was, "# juggernaut:ignore[string, atom] why\nf(1)\n") == [1]
    end
  end

  describe "added/2, regions and whole files" do
    @region """
    # juggernaut:ignore-start why
    f(1)
    g(2)
    # juggernaut:ignore-end
    h(3)
    """

    test "a region that grew over other code is new, one that shrank is not" do
      grown = "# juggernaut:ignore-start why\nf(1)\ng(2)\nh(3)\n# juggernaut:ignore-end\n"
      shrunk = "# juggernaut:ignore-start why\nf(1)\n# juggernaut:ignore-end\ng(2)\nh(3)\n"
      assert added(@region, @region) == []
      assert added(@region, grown) == [1]
      assert added(@region, shrunk) == []
    end

    test "code written inside a region is newly ignored; a blank line or a note is not" do
      edited = String.replace(@region, "g(2)", "g(2)\nnew(4)")
      noted = String.replace(@region, "g(2)", "\n# a note\ng(2)")
      assert added(@region, edited) == [1]
      assert added(@region, noted) == []
    end

    test "a comment for the whole file is new, whatever the file ignored line by line" do
      file = "# juggernaut:ignore-file why\n"
      assert added("f(1) # juggernaut:ignore why\n", file <> "f(1)\n") == [1]
      assert added(file <> "f(1)\n", file <> "f(2)\ng(3)\n") == []
      assert added("# juggernaut:ignore-file[integer] why\nf(1)\n", file <> "f(1)\n") == [1]
    end

    test "under one for the whole file, a comment for a line adds nothing" do
      was = "# juggernaut:ignore-file why\nf(1)\n"
      assert added(was, "g(2) # juggernaut:ignore why\n") == []
      integers = "# juggernaut:ignore-file[integer] why\nf(1)\n"
      assert added(integers, "g(2) # juggernaut:ignore why\n") == [1]
    end
  end

  describe "entry/2" do
    test "has the keys of the agent document; null for no filter and for no reason" do
      {_lines, [plain, filtered]} =
        parsed("# mutare:ignore\nf(1)\n# juggernaut:ignore[integer:zero,string] why\ng(2)\n")

      assert Added.entry("lib/a.ex", plain) == %{
               "file" => "lib/a.ex",
               "line" => 1,
               "prefix" => "mutare:ignore",
               "filter" => nil,
               "reason" => nil
             }

      assert Added.entry("lib/a.ex", filtered) == %{
               "file" => "lib/a.ex",
               "line" => 3,
               "prefix" => "juggernaut:ignore",
               "filter" => ["integer:zero", "string"],
               "reason" => "why"
             }
    end
  end

  describe "comparable/3" do
    defp record(overrides) do
      Map.merge(
        %{
          "run_id" => "r",
          "commit" => "1a2b3c4",
          "scope" => "full",
          "exit_code" => 0,
          "argv" => ["--full"]
        },
        overrides
      )
    end

    test "is the newest scored full run with a commit" do
      records = [
        record(%{"run_id" => "r1"}),
        record(%{"run_id" => "r2", "exit_code" => 1}),
        record(%{"run_id" => "r3", "exit_code" => 3}),
        record(%{"run_id" => "r4", "commit" => nil}),
        record(%{"run_id" => "r5", "scope" => "changed"}),
        record(%{"run_id" => "r6", "scope" => "files"})
      ]

      assert Added.comparable(records, %{kind: :full}, ["--full"])["run_id"] == "r2"
      assert Added.comparable([], %{kind: :full}, []) == nil
    end

    test "for named files, also a run of the same command" do
      files = record(%{"run_id" => "r2", "scope" => "files", "argv" => ["--files", "lib/a.ex"]})
      records = [record(%{"run_id" => "r1"}), files]

      assert Added.comparable(records, %{kind: :files}, ["--files", "lib/a.ex"])["run_id"] == "r2"
      assert Added.comparable(records, %{kind: :files}, ["--files", "lib/b.ex"])["run_id"] == "r1"
      # The same command of another scope is no full run.
      assert Added.comparable([files], %{kind: :full}, ["--files", "lib/a.ex"]) == nil
    end
  end

  describe "find/2, a comparison that fails" do
    @source "defmodule A do\n  def f(x), do: x + 1 # juggernaut:ignore why\nend\n"

    # A repository with `lib/a.ex` committed on main, then edited; `git` wraps a real one.
    defp failing(dir, git) do
      for args <- [["init", "-q", "-b", "main"], ["config", "user.email", "t@example.com"]],
          do: {:ok, _} = Git.run(args, dir)

      {:ok, _} = Git.run(["config", "user.name", "t"], dir)
      File.mkdir_p!(Path.join(dir, "lib"))
      File.write!(Path.join(dir, "lib/a.ex"), @source)
      {:ok, _} = Git.run(["add", "."], dir)
      {:ok, _} = Git.run(["commit", "-q", "-m", "a"], dir)
      {:ok, short} = Git.run(["rev-parse", "--short=7", "HEAD"], dir)
      {:ok, full} = Git.run(["rev-parse", "HEAD"], dir)
      File.write!(Path.join(dir, "lib/a.ex"), @source <> "# edited\n")

      ctx = %{
        root: dir,
        prefixes: @prefixes,
        git: fn args, root -> git.(args, root) || Git.run(args, root) end,
        scope: %{kind: :changed, ref: "main"},
        base: "main",
        argv: [],
        records: []
      }

      files = [%{path: "lib/a.ex", directives: Mutator.ignores(@source, @prefixes).directives}]
      {files, ctx, String.trim(short), String.trim(full)}
    end

    @tag :tmp
    test "names the file git cannot show, with no hint to run without git", %{tmp_dir: dir} do
      {files, ctx, short, full} =
        failing(dir, fn
          ["cat-file" | _args], _root -> {:error, "fatal: bad object"}
          _args, _root -> nil
        end)

      assert {[], nil, why} = Added.find(files, ctx)
      assert why == "with #{short}: cannot read lib/a.ex at #{full}: fatal: bad object"
    end

    @tag :tmp
    test "names the file it cannot read", %{tmp_dir: dir} do
      {files, ctx, short, _full} = failing(dir, fn _args, _root -> nil end)
      # Deleted since: git lists it as changed, and there is nothing to read now.
      File.rm!(Path.join(dir, "lib/a.ex"))

      assert {[], nil, why} = Added.find(files, ctx)
      assert why == "with #{short}: cannot read lib/a.ex now: no such file or directory"
    end

    @tag :tmp
    test "says what it was finding when finding the commit raises", %{tmp_dir: dir} do
      {files, ctx, _short, _full} =
        failing(dir, fn
          ["merge-base" | _args], _root -> raise "boom"
          _args, _root -> nil
        end)

      assert Added.find(files, ctx) ==
               {[], nil, "because finding the commit to compare with failed: boom"}
    end
  end
end
