defmodule Juggernaut.ColumnsTest do
  @moduledoc """
  Code with characters of several codepoints gets the mutants, the patches and the
  metamutant of the same code in ASCII, in the same places (HOL-601).
  """

  use Juggernaut.UnitCase, async: true

  import Juggernaut.MutatorHelpers

  alias Juggernaut.Diff
  alias Juggernaut.Sandbox.MixExs
  alias Juggernaut.Schemata

  # What stands for the text under test in the ASCII code.
  @ascii "zqx"

  # `{original, replacement, patched file}` of each mutant, then the metamutant.
  defp made(source) do
    %{mutants: mutants, warnings: warnings} = mutate(source)
    lines = String.split(source, "\n")

    changes =
      for m <- mutants,
          do: {m.original, m.replacement, Diff.patch(lines, m.location, m.replacement)}

    [unit] = Schemata.units([%{file: "lib/t.ex", source: source, mutants: mutants}])
    reasons = unit.excluded |> Map.values() |> Enum.map(& &1.reason) |> Enum.sort()

    {changes, unit.rendered, reasons,
     for(%{code: :unclear_column, line: line} <- warnings, do: line)}
  end

  defp in_place({changes, rendered, reasons, unclear}, text) do
    put = &String.replace(&1, @ascii, text)

    {for(
       {original, replacement, lines} <- changes,
       do: {put.(original), put.(replacement), Enum.map(lines, put)}
     ), put.(rendered), reasons, unclear}
  end

  defp assert_as_ascii(code, text) do
    ascii = made(module(code))
    assert {[_ | _], _rendered, _reasons, []} = ascii

    assert {code, made(module(String.replace(code, @ascii, text)))} ==
             {code, in_place(ascii, text)}
  end

  # `\u{...}` in the lists below is the character itself in the code.
  @in_strings [
    combining: "e\u0301",
    emoji: "\u2764\uFE0F",
    family: "\u{1F468}\u200D\u{1F469}\u200D\u{1F467}",
    flag: "\u{1F1EC}\u{1F1E7}",
    skin_tone: "\u{1F44B}\u{1F3FD}",
    keycap: "#\uFE0F\u20E3",
    jamo: "\u1112\u1161\u11AB",
    devanagari: "नमस्ते",
    thai: "ที่นี่"
  ]

  # The parser counts their first codepoint by itself.
  @leading [combining: "\u0301", variation: "\uFE0F", joiner: "\u200D"]

  @names [hindi: "नाम", one_letter: "ने", thai: "ที่", long: "नमस्ते"]

  describe "after text in" do
    for {name, text} <- @in_strings do
      test "a string, a sigil or a quoted atom: #{name}" do
        for code <- [
              ~S|def f(a, b), do: {"zqx", a + b}|,
              ~S|def f(a, b), do: {~s(zqx), a + b}|,
              ~S|def f(a, b), do: {~w(zqx x)a, a + b}|,
              ~S|def f(a, b), do: {:"zqx", a + b}|,
              ~S|def f(a, b), do: ["zqx": a + b]|,
              ~S|def f(a, b), do: {"zqx", a + b, "zqx", b - a}|,
              ~S|def f(a, b), do: {"zqx#{a + b}zqx", !a && b}|,
              "def f(a, b) do\r\n  {\"zqx\r\nxzqx\", a + b}\r\nend",
              "def f(a, b) do\n  {\"\"\"\n  zqx\n  \"\"\", a + b}\nend",
              "def f(a, b) do\n  \"\"\"\n  zqx \#{a + b} zqx\n  \"\"\"\nend",
              "def f(a, b) do\n  # zqx\n  a + b # zqx\nend",
              ~S|def f(c, a \\ "zqx", b) when c != "zqx" and a > 1, do: if(c == "zqx" && !a, do: b)|
            ],
            do: assert_as_ascii(code, unquote(text))
      end
    end

    for {name, text} <- @leading do
      test "a string where the parser counts codepoints: #{name}" do
        for code <- [
              ~S|def f(a, b), do: {"zqx", a + b}|,
              ~S|def f(a, b), do: {"#{a}zqx", a + b}|,
              ~S|def f(a, b), do: {"\"zqx", a + b}|,
              ~S|def f(a, b), do: {"\\zqx", a + b}|,
              ~S|def f(a, b), do: {"\nzqx", a + b}|,
              ~S|def f(a, b), do: {~r/xzqx/, a + b}|,
              "def f(c, a) do\n  if c == \"zqx\" && !a do\n    :yes\n  else\n    :no\n  end\nend"
            ],
            do: assert_as_ascii(code, unquote(text))
      end
    end

    for {name, text} <- @names do
      test "a name, an atom or a keyword key: #{name}" do
        for code <- [
              "def f(zqx, a) do\n  if zqx && !a do\n    :yes\n  else\n    :no\n  end\nend",
              "def f(zqx, a, b) do\n  if zqx > -a + b do\n    :yes\n  else\n    :no\n  end\nend",
              "def f(a) do\n  Enum.map([1], fn _zqx -> not a end)\nend",
              "def f(zqx, a, b), do: {zqx, a + b}",
              "def f(a, b), do: {:zqx, a + b}",
              "def f(zqx, a, b), do: if(zqx && a not in b, do: 1)",
              "def f(a, b), do: [zqx: a + b]",
              "def f(zqx, a, b), do: {zqx, !a && b }",
              "def f(a, zqx) when a > 1, do: a + zqx",
              "def f(zqx, a), do: zqx |> Enum.map(a) |> Enum.reject(a) # zqx",
              "def f(zqx, zqx2) do\n  zqx == zqx2 and zqx <> zqx2\nend",
              "def f(zqx) do\n  case zqx do\n    %{zqx: zqx} when zqx > 1 -> foo(zqx); bar(zqx)\n    _zqx -> 2\n  end\nend"
            ],
            do: assert_as_ascii(code, unquote(text))
      end
    end
  end

  describe "where the place cannot be told" do
    defp families(code, families) do
      %{mutants: mutants, warnings: warnings} = mutate(module(code), families: families)

      {for(m <- mutants, do: m.original),
       for(%{line: line, code: code} <- warnings, do: {code, line})}
    end

    test "the mutants are left out, with one warning for the line" do
      # After a name and an emoji the parser's column is neither count.
      code = "def f(नाम, a) do\n  {नाम, \"❤️\", a + 1}\nend\ndef g(a), do: a + 2"
      assert families(code, [:arithmetic]) == {["a + 2"], [{:unclear_column, 3}]}
      assert {_originals, [{:unclear_column, 3}]} = families(code, [:arithmetic, :integer])

      assert [%{message: message}] = mutate(module(code), families: [:arithmetic]).warnings
      assert message =~ "some mutants on this line are left out:"

      # What stands before the emoji is in place, and so is the next line.
      code = "def f(नाम, a) do\n  {नाम, a + 1, \"❤️\",\n   a + 2}\nend"
      assert families(code, [:arithmetic]) == {["a + 1", "a + 2"], []}
    end

    test "so is one whose text stands twice in reach: it may be the other" do
      # Two columns apart in codepoints, so the second 1 reads as the third in characters.
      assert {originals, [{:unclear_column, 2}]} =
               families("def f(नमस्ते), do: {नमस्ते, 1,1,1}", [:integer])

      assert Enum.uniq(originals) -- ["1"] == []
      assert {["1" | _], []} = families("def f(नमस्ते), do: {नमस्ते, 1}", [:integer])
    end

    # Each mutant of `code` with the texts put in is one the ASCII code has there too; the
    # others are left out, with the warning.
    defp placed_as_ascii(code, texts) do
      put = fn text ->
        Enum.reduce(texts, text, fn {a, t}, acc -> String.replace(acc, a, t) end)
      end

      {ascii, _rendered, _reasons, []} = made(module(code))

      in_place =
        for {original, replacement, lines} <- ascii,
            do: {put.(original), put.(replacement), Enum.map(lines, put)}

      {changes, _rendered, _reasons, unclear} = made(module(put.(code)))
      assert changes -- in_place == []
      assert unclear == if(changes == in_place, do: [], else: [2])
      changes
    end

    test "so is a list or an expression read inside its brackets or its parentheses" do
      # The text inside `[...]` reads as a keyword list without brackets, and `(a + 1)` as
      # `a + 1`: neither is where the parser put them.
      for code <- [
            ~S|def f(zqx, a, b), do: {"zqz", [zqy: a - b]}|,
            ~S|def f(zqx, a, b), do: {"zqz", [1], a - b}|,
            ~S|def f(zqx, a), do: {"zqz", to_string(a + 1)}|,
            ~S|def f(zqx, a), do: {zqx, "zqz", to_string(a + 1)}|,
            ~S|def f(zqx, a), do: {"zqz" <> to_string(a + 1), zqx}|
          ] do
        changes = placed_as_ascii(code, [{"zqx", "की"}, {"zqy", "ठीक"}, {"zqz", "❤️"}])

        for {_original, _replacement, lines} <- changes,
            do: refute(Enum.any?(lines, &(&1 =~ ~r/\[\[\]\]|to_stringa/)))
      end
    end

    # Round 3: Elixir keeps no `parens` on `(not a)` or `(!a)`, so the call's parentheses
    # read as the node. Each is left out, with the warning, never patched as `IO.inspecta`.
    test "so is a unary not or ! read inside a call's parentheses" do
      for name <- ["की", "é", "ที่"],
          code <- [
            ~S|def f(zqx, a), do: {zqx, "zqz", IO.inspect(not a)}|,
            ~S|def f(zqx, a), do: {zqx, "zqz", Kernel.to_string(!a)}|,
            ~S|def f(zqx, a), do: {zqx, "zqz", g(not a)}|,
            ~S|def f(zqx, a), do: {zqx, "zqz", g(!a)}|,
            ~S|def f(zqx, a), do: {zqx, "zqz", g(!(a > 1))}|,
            ~S|def f(zqx, a), do: {zqx, "zqz", g(a not in [1])}|,
            ~S|def f(zqx, a) when is_boolean(not a), do: {zqx, "zqz"}|
          ] do
        changes = placed_as_ascii(code, [{"zqx", name}, {"zqz", "❤️"}])

        for {_original, _replacement, lines} <- changes,
            do: refute(Enum.any?(lines, &(&1 =~ ~r/(inspect|to_string|g)(a|true|false)\b/)))
      end
    end

    # Round 3: after an emoji of three or more codepoints, `Enum.reverse` is not the text of
    # `Enum.reverse()`; a zero-arity remote call keeps its parentheses.
    test "a zero-arity remote call after a long emoji is placed with its parentheses" do
      for emoji <- ["👨‍👩", "👨‍👩‍👧", "#️⃣"],
          code <- [
            ~S'def f(a), do: {"zqz", a |> Enum.reverse() |> Enum.sort()}',
            ~S'def f(a), do: {"zqz", a + System.os_time()}',
            ~S'def f(a), do: {"zqz", if(a, do: 1, else: System.unique_integer())}'
          ] do
        {ascii, _rendered, _reasons, []} = made(module(code))

        assert length(placed_as_ascii(code, [{"zqz", emoji}])) == length(ascii),
               inspect({emoji, code})
      end
    end

    # A reading in parentheses or brackets misplaced these (`x <= 00`, `true0`, `(true)`).
    test "a text alone or as a keyword key only is read for the node" do
      placed_as_ascii(~S|def f(x, a) when a == "zqz" or x < 0, do: -a|, [{"zqz", "❤️"}])

      placed_as_ascii(~S|def f(zqx, a), do: ((zqx + 1)) == "zqz" && ((a))|, [
        {"zqx", "की"},
        {"zqz", "❤️"}
      ])
    end

    test "before the emoji, a written list, a keyword key and parentheses are placed" do
      code = ~S|def f(zqx, a, b), do: {zqx, [a, b], x = (a + b), (a + 1) * 2, [zqy: a], "zqz", x}|
      texts = [{"zqx", "की"}, {"zqy", "ठीक"}, {"zqz", "❤️"}]
      placed = for {original, _replacement, _lines} <- placed_as_ascii(code, texts), do: original

      for original <- ["[a, b]", "(a + b)", "(a + 1)", "[ठीक: a]", "ठीक:"],
          do: assert(original in placed, original)
    end

    test "so is a removed pipe stage" do
      code = "def f(नाम, a), do: {नाम, \"❤️\", a |> Enum.reverse()}"
      assert families(code, [:call_removal]) == {[], [{:unclear_column, 2}]}
    end

    test "a function with an argument that cannot be placed is not lifted" do
      source = module("def f(%{नाम: \"❤️\"}, a), do: a\ndef f(_, _), do: 2")
      %{mutants: mutants} = mutate(source, families: [:clause_drop])
      [unit] = Schemata.units([%{file: "lib/t.ex", source: source, mutants: mutants}])

      for %{reason: reason} <- Map.values(unit.excluded),
          do: assert(reason =~ "a clause head of f/2 is unusual")

      assert map_size(unit.excluded) > 0
    end
  end

  test "a relative path in mix.exs is made absolute after such characters" do
    for text <- ["❤️", "नाम"] do
      source = ~s|defmodule P do\n  def deps, do: [{:"#{text}", path: "../a"}]\nend\n|
      assert MixExs.rewrite(source, "/w/p") == String.replace(source, "../a", "/w/a")
    end

    source = ~s|defmodule P do\n  def deps, do: [{:नाम, path: "../a"}]\nend\n|
    assert MixExs.rewrite(source, "/w/p") == String.replace(source, "../a", "/w/a")
  end
end
