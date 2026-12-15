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
end
