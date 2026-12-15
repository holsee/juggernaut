defmodule Juggernaut.DiffTest do
  use Juggernaut.UnitCase, async: true

  import Juggernaut.MutatorHelpers

  alias Juggernaut.Diff

  defp node_at(source, fun) do
    {:ok, ast} = Sourceror.parse_string(source)

    {_ast, found} =
      Macro.prewalk(ast, nil, fn node, acc -> {node, acc || if(fun.(node), do: node)} end)

    {found, String.split(source, "\n")}
  end

  defp range_of(source, fun) do
    {node, lines} = node_at(source, fun)
    {:ok, range} = Diff.range(node, lines)
    {range, Diff.slice(lines, range)}
  end

  defp heredoc?({:__block__, meta, [text]}) when is_binary(text),
    do: Keyword.get(meta, :delimiter) == ~s(""")

  defp heredoc?(_node), do: false

  describe "range/2 corrects Sourceror's literal ranges" do
    test "a string with an escaped closing delimiter after an interpolation" do
      source = ~S|x = "a#{b}\""|
      {range, text} = range_of(source, &match?({:<<>>, _, _}, &1))
      assert text == ~S|"a#{b}\""|
      assert range == %{start: {1, 5}, end: {1, 14}}
    end

    test "a sigil with an escaped delimiter keeps its modifiers" do
      source = ~S|x = ~r/a\/b/iu|
      {_range, text} = range_of(source, &match?({:sigil_r, _, _}, &1))
      assert text == ~S|~r/a\/b/iu|
    end

    test "a literal of several lines ends on its last one, past what its interpolation holds" do
      source = ~S|x = ~s"a| <> "\n" <> ~S|#{f(%{b: "c"})} é\" d| <> "\n" <> ~S|e"abc <> y|
      {range, text} = range_of(source, &match?({:sigil_s, _, _}, &1))
      assert range == %{start: {1, 5}, end: {3, 6}}
      assert text == String.trim_trailing(String.trim_leading(source, "x = "), " <> y")
    end

    test "a heredoc spans to its closing delimiter" do
      source = "x = \"\"\"\n  one\n  two\n  \"\"\"\ny = 1"
      {range, text} = range_of(source, &heredoc?/1)
      assert range.start == {1, 5}
      assert range.end == {4, 6}
      assert text == "\"\"\"\n  one\n  two\n  \"\"\""
    end

    test "`a not in b` starts at `a`" do
      {_range, text} = range_of("x = a not in b", &match?({:not, _, _}, &1))
      assert text == "a not in b"
    end
  end

  # HOL-601: the parser counts a character of several codepoints in a string as one column.
  describe "a mutant after a character of several codepoints" do
    for {name, literal} <- [
          combining: ~S("é"),
          emoji: ~S("❤️"),
          family: ~S("\u{1F468}‍\u{1F469}‍\u{1F467}"),
          interpolated: ~S("é#{a}é"),
          sigil: ~S(~s|é|),
          quoted_atom: ~S(:"é")
        ] do
      test "is cut out and patched in place: #{name}" do
        # The characters themselves, not their escapes.
        literal = Regex.replace(~r/\\u(?:\{(\w+)\}|(\w{4}))/, unquote(literal), &char/3)
        refute literal =~ "\\u"
        # A module of its own: compiling `T` races the other async tests that compile `T`.
        source =
          "defmodule Juggernaut.DiffTest.Wide do\ndef f(a, b), do: {#{literal}, a + b}\nend\n"

        assert %{mutants: [_ | _] = mutants} = mutate(source, families: [:arithmetic])
        assert Enum.uniq(Enum.map(mutants, & &1.original)) == ["a + b"]
        assert compile_failures(source) == []

        lines = String.split(source, "\n")
        [mutant | _] = mutants
        patched = Diff.patch(lines, mutant.location, mutant.replacement)
        assert Enum.at(patched, 1) == "def f(a, b), do: {#{literal}, #{mutant.replacement}}"
      end
    end

    defp char(_match, braced, plain), do: <<String.to_integer(braced <> plain, 16)::utf8>>
  end

  describe "replacement_text/3" do
    test "keeps parentheses written around the node" do
      {node, lines} = node_at("x = (a + b) * 2", &match?({:+, _, _}, &1))
      {:ok, range} = Diff.range(node, lines)
      original = Diff.slice(lines, range)
      assert original == "(a + b)"
      assert Diff.replacement_text(node, original, "a - b") == "(a - b)"
    end

    test "leaves other nodes and deletions as rendered" do
      {node, _lines} = node_at("x = a + b", &match?({:+, _, _}, &1))
      assert Diff.replacement_text(node, "a + b", "a - b") == "a - b"
      assert Diff.replacement_text(:atom, "x", "") == ""
    end
  end

  describe "slice/2, patch/3 and unified/3" do
    @lines ["def f(a) do", "  a +", "    1", "end"]
    @range %{start: {2, 3}, end: {3, 6}}

    test "slice spans lines" do
      assert Diff.slice(@lines, @range) == "a +\n    1"
    end

    test "patch replaces the range and re-indents later lines" do
      assert Diff.patch(@lines, @range, "g(\n  a)") == ["def f(a) do", "  g(", "    a)", "end"]
    end

    test "a deletion that leaves only blanks removes the lines" do
      assert Diff.patch(["a", "  def f, do: 1", "b"], %{start: {2, 3}, end: {2, 16}}, "") == [
               "a",
               "b"
             ]
    end

    test "unified shows one hunk; a one-line change is `@@ -L +L @@`" do
      assert Diff.unified(["x = a + b"], %{start: {1, 5}, end: {1, 10}}, "a - b") ==
               "@@ -1 +1 @@\n-x = a + b\n+x = a - b\n"

      assert Diff.unified(@lines, @range, "2") == "@@ -2,2 +2 @@\n-  a +\n-    1\n+  2\n"

      assert Diff.unified(["a", "  def f, do: 1"], %{start: {2, 3}, end: {2, 16}}, "") ==
               "@@ -2 +2,0 @@\n-  def f, do: 1\n"
    end
  end

  describe "an operator ending in a multi-line literal" do
    test "ends with the literal, not over the text after it" do
      for {code, original} <- [
            {~s|def f(x), do: [x == "a\nb", 2]|, ~s|x == "a\nb"|},
            {~s|def f(x), do: {x == ~c"ab\ncd", 1}|, ~s|x == ~c"ab\ncd"|},
            {~s|def f(x), do: [x == ~w(a\n  b), 3]|, ~s|x == ~w(a\n  b)|},
            {~s|def f(x), do: [x == y() <> "c\nd", 6]|, ~s|x == y() <> "c\nd"|}
          ] do
        mutants = code |> module() |> mutate(families: [:relational]) |> Map.fetch!(:mutants)
        assert [%{original: ^original, replacement: replacement}] = mutants
        assert replacement == String.replace(original, "==", "!=")
      end
    end
  end

  describe "separate_sign/3" do
    test "a signed replacement right after a sign is parenthesised" do
      lines = ["x = -0.05 + +1 - y"]
      assert Diff.separate_sign("-0.95", lines, %{start: {1, 6}, end: {1, 10}}) == "(-0.95)"
      assert Diff.separate_sign("-1", lines, %{start: {1, 14}, end: {1, 15}}) == "(-1)"
      assert Diff.separate_sign("0.95", lines, %{start: {1, 6}, end: {1, 10}}) == "0.95"
      assert Diff.separate_sign("-y", lines, %{start: {1, 18}, end: {1, 19}}) == "-y"
      assert Diff.separate_sign("-1", ["1"], %{start: {1, 1}, end: {1, 2}}) == "-1"
    end

    test "the literal under a unary minus mutates to a parsing mutant" do
      # `-0` → `-1` lowers the written value (pred); `-(-1)` raises it (succ).
      assert changes("def f, do: -0", :integer) == [{"0", "1", "pred"}, {"0", "(-1)", "succ"}]

      assert {"0.05", "(-0.95)", "succ"} in changes(~S"def f(t \\ -0.05), do: t", :float)
    end
  end

  test "a mutant's diff patches only its site, keeping the file's own spelling" do
    source = module("def f(a),   do: a + 0x10")
    [mutant | _rest] = mutate(source, families: [:arithmetic]).mutants
    assert mutant.diff == "@@ -2 +2 @@\n-def f(a),   do: a + 0x10\n+def f(a),   do: a - 0x10\n"
  end

  # Every node of each source that range/2 places, as {start, end, text}, in prewalk order:
  # parentheses around a block on the same line, on other lines and across blank lines and
  # tabs; operands in parentheses; signs; sigils with escaped closers and modifiers; strings
  # whose interpolation holds braces and quotes; heredocs indented with tabs and holding
  # their own delimiter; operators ending in a literal of several lines.
  @every_node [
    {"x = (not y)",
     [
       {{1, 1}, {1, 12}, "x = (not y)"},
       {{1, 1}, {1, 2}, "x"},
       {{1, 5}, {1, 12}, "(not y)"},
       {{1, 6}, {1, 11}, "not y"},
       {{1, 10}, {1, 11}, "y"}
     ]},
    {"x = ( not y )",
     [
       {{1, 1}, {1, 14}, "x = ( not y )"},
       {{1, 1}, {1, 2}, "x"},
       {{1, 5}, {1, 14}, "( not y )"},
       {{1, 7}, {1, 12}, "not y"},
       {{1, 11}, {1, 12}, "y"}
     ]},
    {"x = (\n  not y\n)",
     [
       {{1, 1}, {3, 2}, "x = (\n  not y\n)"},
       {{1, 1}, {1, 2}, "x"},
       {{1, 5}, {3, 2}, "(\n  not y\n)"},
       {{2, 3}, {2, 8}, "not y"},
       {{2, 7}, {2, 8}, "y"}
     ]},
    {"x = (\n\n  not y\n\n)",
     [
       {{1, 1}, {5, 2}, "x = (\n\n  not y\n\n)"},
       {{1, 1}, {1, 2}, "x"},
       {{1, 5}, {5, 2}, "(\n\n  not y\n\n)"},
       {{3, 3}, {3, 8}, "not y"},
       {{3, 7}, {3, 8}, "y"}
     ]},
    {"x =\n(\tnot y\t)",
     [
       {{1, 1}, {2, 10}, "x =\n(\tnot y\t)"},
       {{1, 1}, {1, 2}, "x"},
       {{2, 1}, {2, 10}, "(\tnot y\t)"},
       {{2, 3}, {2, 8}, "not y"},
       {{2, 7}, {2, 8}, "y"}
     ]},
    {"(not y)", [{{1, 1}, {1, 8}, "(not y)"}, {{1, 2}, {1, 7}, "not y"}, {{1, 6}, {1, 7}, "y"}]},
    {"f((not y))",
     [
       {{1, 1}, {1, 11}, "f((not y))"},
       {{1, 3}, {1, 10}, "(not y)"},
       {{1, 4}, {1, 9}, "not y"},
       {{1, 8}, {1, 9}, "y"}
     ]},
    {"x =  ((not y))",
     [
       {{1, 1}, {1, 15}, "x =  ((not y))"},
       {{1, 1}, {1, 2}, "x"},
       {{1, 6}, {1, 15}, "((not y))"},
       {{1, 8}, {1, 13}, "not y"},
       {{1, 12}, {1, 13}, "y"}
     ]},
    {"x = (not y)  # c",
     [
       {{1, 1}, {1, 12}, "x = (not y)"},
       {{1, 1}, {1, 2}, "x"},
       {{1, 5}, {1, 12}, "(not y)"},
       {{1, 6}, {1, 11}, "not y"},
       {{1, 10}, {1, 11}, "y"}
     ]},
    {"x = (not\n y)",
     [
       {{1, 1}, {2, 4}, "x = (not\n y)"},
       {{1, 1}, {1, 2}, "x"},
       {{1, 5}, {2, 4}, "(not\n y)"},
       {{1, 6}, {2, 3}, "not\n y"},
       {{2, 2}, {2, 3}, "y"}
     ]},
    {"def f, do: (\n\n  not y)",
     [
       {{1, 1}, {3, 8}, "def f, do: (\n\n  not y"},
       {{1, 5}, {1, 6}, "f"},
       {{1, 8}, {3, 8}, "do: (\n\n  not y"},
       {{1, 8}, {3, 8}, "do: (\n\n  not y"},
       {{1, 8}, {1, 11}, "do:"},
       {{1, 12}, {3, 9}, "(\n\n  not y)"},
       {{3, 3}, {3, 8}, "not y"},
       {{3, 7}, {3, 8}, "y"}
     ]},
    {"x = [\n  (not y),\n  (not z)\n]",
     [
       {{1, 1}, {4, 2}, "x = [\n  (not y),\n  (not z)\n]"},
       {{1, 1}, {1, 2}, "x"},
       {{1, 5}, {4, 2}, "[\n  (not y),\n  (not z)\n]"},
       {{2, 4}, {3, 9}, "not y),\n  (not z"},
       {{2, 3}, {2, 10}, "(not y)"},
       {{2, 4}, {2, 9}, "not y"},
       {{2, 8}, {2, 9}, "y"},
       {{3, 3}, {3, 10}, "(not z)"},
       {{3, 4}, {3, 9}, "not z"},
       {{3, 8}, {3, 9}, "z"}
     ]},
    {"x = (a and b)",
     [
       {{1, 1}, {1, 14}, "x = (a and b)"},
       {{1, 1}, {1, 2}, "x"},
       {{1, 5}, {1, 14}, "(a and b)"},
       {{1, 6}, {1, 7}, "a"},
       {{1, 12}, {1, 13}, "b"}
     ]},
    {"x = (a) and b",
     [
       {{1, 1}, {1, 14}, "x = (a) and b"},
       {{1, 1}, {1, 2}, "x"},
       {{1, 5}, {1, 14}, "(a) and b"},
       {{1, 5}, {1, 8}, "(a)"},
       {{1, 13}, {1, 14}, "b"}
     ]},
    {"x = a and (b)",
     [
       {{1, 1}, {1, 14}, "x = a and (b)"},
       {{1, 1}, {1, 2}, "x"},
       {{1, 5}, {1, 14}, "a and (b)"},
       {{1, 5}, {1, 6}, "a"},
       {{1, 11}, {1, 14}, "(b)"}
     ]},
    {"x = (\n  a and b\n)",
     [
       {{1, 1}, {3, 2}, "x = (\n  a and b\n)"},
       {{1, 1}, {1, 2}, "x"},
       {{1, 5}, {3, 2}, "(\n  a and b\n)"},
       {{2, 3}, {2, 4}, "a"},
       {{2, 9}, {2, 10}, "b"}
     ]},
    {"x = (y)", [{{1, 1}, {1, 8}, "x = (y)"}, {{1, 1}, {1, 2}, "x"}, {{1, 5}, {1, 8}, "(y)"}]},
    {"x = (true)",
     [{{1, 1}, {1, 11}, "x = (true)"}, {{1, 1}, {1, 2}, "x"}, {{1, 5}, {1, 11}, "(true)"}]},
    {"x = (-1)",
     [
       {{1, 1}, {1, 9}, "x = (-1)"},
       {{1, 1}, {1, 2}, "x"},
       {{1, 5}, {1, 9}, "(-1)"},
       {{1, 7}, {1, 8}, "1"}
     ]},
    {"x = - -1",
     [
       {{1, 1}, {1, 9}, "x = - -1"},
       {{1, 1}, {1, 2}, "x"},
       {{1, 5}, {1, 9}, "- -1"},
       {{1, 7}, {1, 9}, "-1"},
       {{1, 8}, {1, 9}, "1"}
     ]},
    {"x = +1",
     [
       {{1, 1}, {1, 7}, "x = +1"},
       {{1, 1}, {1, 2}, "x"},
       {{1, 5}, {1, 7}, "+1"},
       {{1, 6}, {1, 7}, "1"}
     ]},
    {"x = a+-1",
     [
       {{1, 1}, {1, 9}, "x = a+-1"},
       {{1, 1}, {1, 2}, "x"},
       {{1, 5}, {1, 9}, "a+-1"},
       {{1, 5}, {1, 6}, "a"},
       {{1, 7}, {1, 9}, "-1"},
       {{1, 8}, {1, 9}, "1"}
     ]},
    {"x = a not in b",
     [
       {{1, 1}, {1, 15}, "x = a not in b"},
       {{1, 1}, {1, 2}, "x"},
       {{1, 5}, {1, 15}, "a not in b"},
       {{1, 5}, {1, 15}, "a not in b"},
       {{1, 5}, {1, 6}, "a"},
       {{1, 14}, {1, 15}, "b"}
     ]},
    {"x = (a not in b)",
     [
       {{1, 1}, {1, 16}, "x = (a not in b"},
       {{1, 1}, {1, 2}, "x"},
       {{1, 8}, {1, 16}, "not in b"},
       {{1, 6}, {1, 16}, "a not in b"},
       {{1, 6}, {1, 16}, "a not in b"},
       {{1, 6}, {1, 7}, "a"},
       {{1, 15}, {1, 16}, "b"}
     ]},
    {"x = not (a in b)",
     [
       {{1, 1}, {1, 17}, "x = not (a in b)"},
       {{1, 1}, {1, 2}, "x"},
       {{1, 5}, {1, 17}, "not (a in b)"},
       {{1, 9}, {1, 17}, "(a in b)"},
       {{1, 10}, {1, 11}, "a"},
       {{1, 15}, {1, 16}, "b"}
     ]},
    {"x = ~r<a>i",
     [
       {{1, 1}, {1, 11}, "x = ~r<a>i"},
       {{1, 1}, {1, 2}, "x"},
       {{1, 5}, {1, 11}, "~r<a>i"},
       {{1, 5}, {1, 7}, "~r"}
     ]},
    {"x = ~s{a\\}b}x",
     [
       {{1, 1}, {1, 14}, "x = ~s{a\\}b}x"},
       {{1, 1}, {1, 2}, "x"},
       {{1, 5}, {1, 14}, "~s{a\\}b}x"},
       {{1, 5}, {1, 7}, "~s"}
     ]},
    {"x = ~S(a\\)b) <> y",
     [
       {{1, 1}, {1, 18}, "x = ~S(a\\)b) <> y"},
       {{1, 1}, {1, 2}, "x"},
       {{1, 5}, {1, 18}, "~S(a\\)b) <> y"},
       {{1, 5}, {1, 13}, "~S(a\\)b)"},
       {{1, 5}, {1, 7}, "~S"},
       {{1, 17}, {1, 18}, "y"}
     ]},
    {"x = ~s(a)u <> y",
     [
       {{1, 1}, {1, 16}, "x = ~s(a)u <> y"},
       {{1, 1}, {1, 2}, "x"},
       {{1, 5}, {1, 16}, "~s(a)u <> y"},
       {{1, 5}, {1, 11}, "~s(a)u"},
       {{1, 5}, {1, 7}, "~s"},
       {{1, 15}, {1, 16}, "y"}
     ]},
    {"x = ~w[a b]a ++ y",
     [
       {{1, 1}, {1, 18}, "x = ~w[a b]a ++ y"},
       {{1, 1}, {1, 2}, "x"},
       {{1, 5}, {1, 18}, "~w[a b]a ++ y"},
       {{1, 5}, {1, 13}, "~w[a b]a"},
       {{1, 5}, {1, 7}, "~w"},
       {{1, 17}, {1, 18}, "y"}
     ]},
    {"x = \"a\#{%{b: 1}}c\"",
     [
       {{1, 1}, {1, 19}, "x = \"a\#{%{b: 1}}c\""},
       {{1, 1}, {1, 2}, "x"},
       {{1, 5}, {1, 19}, "\"a\#{%{b: 1}}c\""},
       {{1, 7}, {1, 17}, "\#{%{b: 1}}"},
       {{1, 7}, {1, 17}, "\#{%{b: 1}}"},
       {{1, 9}, {1, 16}, "%{b: 1}"},
       {{1, 11}, {1, 15}, "b: 1"},
       {{1, 11}, {1, 13}, "b:"},
       {{1, 14}, {1, 15}, "1"},
       {{1, 7}, {1, 13}, "\#{%{b:"}
     ]},
    {"x = \"a\#{%{b: {1}}}\\\"c\" <> y",
     [
       {{1, 1}, {1, 28}, "x = \"a\#{%{b: {1}}}\\\"c\" <> y"},
       {{1, 1}, {1, 2}, "x"},
       {{1, 5}, {1, 28}, "\"a\#{%{b: {1}}}\\\"c\" <> y"},
       {{1, 5}, {1, 23}, "\"a\#{%{b: {1}}}\\\"c\""},
       {{1, 7}, {1, 19}, "\#{%{b: {1}}}"},
       {{1, 7}, {1, 19}, "\#{%{b: {1}}}"},
       {{1, 9}, {1, 18}, "%{b: {1}}"},
       {{1, 11}, {1, 17}, "b: {1}"},
       {{1, 11}, {1, 13}, "b:"},
       {{1, 14}, {1, 17}, "{1}"},
       {{1, 15}, {1, 16}, "1"},
       {{1, 7}, {1, 13}, "\#{%{b:"},
       {{1, 27}, {1, 28}, "y"}
     ]},
    {"x = \"a\#{\"}\"}b\" <> y",
     [
       {{1, 1}, {1, 20}, "x = \"a\#{\"}\"}b\" <> y"},
       {{1, 1}, {1, 2}, "x"},
       {{1, 5}, {1, 20}, "\"a\#{\"}\"}b\" <> y"},
       {{1, 5}, {1, 12}, "\"a\#{\"}\""},
       {{1, 7}, {1, 13}, "\#{\"}\"}"},
       {{1, 7}, {1, 13}, "\#{\"}\"}"},
       {{1, 9}, {1, 12}, "\"}\""},
       {{1, 7}, {1, 13}, "\#{\"}\"}"},
       {{1, 19}, {1, 20}, "y"}
     ]},
    {"x = \"a\n\#{\n  b\n}\nc\" <> y",
     [
       {{1, 1}, {5, 8}, "x = \"a\n\#{\n  b\n}\nc\" <> y"},
       {{1, 1}, {1, 2}, "x"},
       {{1, 5}, {5, 8}, "\"a\n\#{\n  b\n}\nc\" <> y"},
       {{1, 5}, {5, 3}, "\"a\n\#{\n  b\n}\nc\""},
       {{2, 1}, {4, 2}, "\#{\n  b\n}"},
       {{2, 1}, {4, 2}, "\#{\n  b\n}"},
       {{3, 3}, {3, 4}, "b"},
       {{2, 1}, {2, 7}, "\#{"},
       {{5, 7}, {5, 8}, "y"}
     ]},
    {"x = 'a\\'b' ++ y",
     [
       {{1, 1}, {1, 16}, "x = 'a\\'b' ++ y"},
       {{1, 1}, {1, 2}, "x"},
       {{1, 5}, {1, 16}, "'a\\'b' ++ y"},
       {{1, 5}, {1, 11}, "'a\\'b'"},
       {{1, 15}, {1, 16}, "y"}
     ]},
    {"x == \"a\nb\"",
     [{{1, 1}, {2, 3}, "x == \"a\nb\""}, {{1, 1}, {1, 2}, "x"}, {{1, 6}, {2, 3}, "\"a\nb\""}]},
    {"[x <> \"a\nb\", 2]",
     [
       {{1, 1}, {2, 7}, "[x <> \"a\nb\", 2]"},
       {{1, 2}, {2, 6}, "x <> \"a\nb\", 2"},
       {{1, 2}, {2, 3}, "x <> \"a\nb\""},
       {{1, 2}, {1, 3}, "x"},
       {{1, 7}, {2, 3}, "\"a\nb\""},
       {{2, 5}, {2, 6}, "2"}
     ]},
    {"x = ~s\"\"\"\n  a\n  \"\"\"m",
     [
       {{1, 1}, {3, 7}, "x = ~s\"\"\"\n  a\n  \"\"\"m"},
       {{1, 1}, {1, 2}, "x"},
       {{1, 5}, {3, 7}, "~s\"\"\"\n  a\n  \"\"\"m"},
       {{1, 5}, {1, 7}, "~s"}
     ]},
    {"x = ~S'''\n\tb\n\t'''",
     [
       {{1, 1}, {3, 5}, "x = ~S'''\n\tb\n\t'''"},
       {{1, 1}, {1, 2}, "x"},
       {{1, 5}, {3, 5}, "~S'''\n\tb\n\t'''"},
       {{1, 5}, {1, 7}, "~S"}
     ]},
    {"x = \"\"\"\n\t\ta\n\t\t\"\"\"\ny = 1",
     [
       {{1, 1}, {4, 6}, "x = \"\"\"\n\t\ta\n\t\t\"\"\"\ny = 1"},
       {{1, 1}, {3, 6}, "x = \"\"\"\n\t\ta\n\t\t\"\"\""},
       {{1, 1}, {1, 2}, "x"},
       {{1, 5}, {3, 6}, "\"\"\"\n\t\ta\n\t\t\"\"\""},
       {{4, 1}, {4, 6}, "y = 1"},
       {{4, 1}, {4, 2}, "y"},
       {{4, 5}, {4, 6}, "1"}
     ]},
    {"f(x, ~s'''\n  a\n  '''abc)",
     [
       {{1, 1}, {3, 10}, "f(x, ~s'''\n  a\n  '''abc)"},
       {{1, 3}, {1, 4}, "x"},
       {{1, 6}, {3, 9}, "~s'''\n  a\n  '''abc"},
       {{1, 6}, {1, 8}, "~s"}
     ]},
    {"x = \"\"\"\n  a \"\"\" b\n  \"\"\" <> y",
     [
       {{1, 1}, {3, 11}, "x = \"\"\"\n  a \"\"\" b\n  \"\"\" <> y"},
       {{1, 1}, {1, 2}, "x"},
       {{1, 5}, {3, 11}, "\"\"\"\n  a \"\"\" b\n  \"\"\" <> y"},
       {{1, 5}, {3, 6}, "\"\"\"\n  a \"\"\" b\n  \"\"\""},
       {{3, 10}, {3, 11}, "y"}
     ]}
  ]

  defp every_range(source) do
    lines = String.split(source, "\n")
    {:ok, ast} = Sourceror.parse_string(source)

    {_ast, ranges} =
      Macro.prewalk(ast, [], fn node, acc ->
        case Diff.range(node, lines) do
          {:ok, range} -> {node, [{range.start, range.end, Diff.slice(lines, range)} | acc]}
          _other -> {node, acc}
        end
      end)

    Enum.reverse(ranges)
  end

  describe "range/2 of every node" do
    for {source, ranges} <- @every_node do
      test "in #{inspect(source)}" do
        assert every_range(unquote(source)) == unquote(Macro.escape(ranges))
      end
    end
  end
end
