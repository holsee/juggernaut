defmodule Juggernaut.Ignore.ParseTest do
  @moduledoc """
  `Juggernaut.Ignore` called directly: the directives, errors and warnings `parse/3`
  gives for a file's lines and comments, the messages word for word, and how
  `resolve/4`, `unused/2` and `to_mutant_ignore/1` read the directives.
  """
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Ignore
  alias Juggernaut.Ignore.Directive

  @prefixes ["juggernaut:ignore", "mutare:ignore"]

  # The lines of `source` and its comments: every `#` that is not inside a string here.
  defp parse(source, prefixes \\ @prefixes) do
    lines = String.split(source, "\n")

    comments =
      for {text, n} <- Enum.with_index(lines, 1),
          [{column, _}] <- [:binary.matches(text, "#") |> Enum.take(1)] do
        %{line: n, column: column + 1, text: binary_part(text, column, byte_size(text) - column)}
      end

    Ignore.parse(lines, comments, prefixes)
  end

  defp directive(fields), do: struct!(Directive, fields)

  describe "parse/3 directives" do
    test "each scope with the lines it covers, in line order whatever the comment order" do
      lines = [
        "x = 1 # mutare:ignore after code",
        "# mutare:ignore on its own line",
        "# a plain comment",
        "y = 2",
        "# mutare:ignore before a blank line",
        "",
        "z = 3",
        "# mutare:ignore-file whole file",
        "          # mutare:ignore-start region",
        "w = 4",
        "# mutare:ignore-end"
      ]

      comments =
        for {text, n} <- Enum.with_index(lines, 1), String.contains?(text, "#") do
          [{column, _}] = :binary.matches(text, "#") |> Enum.take(1)

          %{
            line: n,
            column: column + 1,
            text: binary_part(text, column, byte_size(text) - column)
          }
        end

      # Given last first, and the region's start at a later column than its end.
      parsed = Ignore.parse(lines, Enum.reverse(comments), @prefixes)
      assert parsed.errors == [] and parsed.warnings == []

      assert parsed.directives == [
               directive(
                 prefix: "mutare:ignore",
                 scope: :line,
                 comment_line: 1,
                 comment_column: 7,
                 first: 1,
                 reason: "after code"
               ),
               directive(
                 prefix: "mutare:ignore",
                 scope: :line,
                 comment_line: 2,
                 comment_column: 1,
                 first: 4,
                 reason: "on its own line"
               ),
               directive(
                 prefix: "mutare:ignore",
                 scope: :line,
                 comment_line: 5,
                 comment_column: 1,
                 first: nil,
                 reason: "before a blank line"
               ),
               directive(
                 prefix: "mutare:ignore",
                 scope: :file,
                 comment_line: 8,
                 comment_column: 1,
                 reason: "whole file"
               ),
               directive(
                 prefix: "mutare:ignore",
                 scope: :region,
                 comment_line: 9,
                 comment_column: 11,
                 first: 9,
                 last: 11,
                 reason: "region"
               )
             ]
    end

    test "directives come in the order their markers complete: a region at its end" do
      parsed =
        parse("""
        # mutare:ignore-start outer
        x = 1 # mutare:ignore inner
        # mutare:ignore-end
        """)

      assert Enum.map(parsed.directives, & &1.reason) == ["inner", "outer"]
    end

    test "family names are lower case letters and underscores only" do
      parsed = parse("x = 1 # mutare:ignore[`integer, integer{]")

      assert Enum.map(parsed.warnings, & &1.message) == [
               ~s(malformed ignore filter item "`integer"),
               ~s(malformed ignore filter item "integer{")
             ]
    end

    test "a directive at the end of the file covers nothing" do
      assert [%Directive{first: nil}] = parse("x = 1\n# mutare:ignore").directives
    end

    test "a filter is a bracket right after the verb; otherwise it is reason text" do
      assert [
               %Directive{filter: [{:integer, nil}], reason: "a ] b"},
               %Directive{filter: nil, reason: "[integer unclosed"},
               %Directive{filter: nil, reason: "because [integer] here"}
             ] =
               parse("""
               x = 1 # mutare:ignore[integer] a ] b
               y = 2 # mutare:ignore[integer unclosed
               z = 3 # mutare:ignore because [integer] here
               """).directives
    end

    test "filter items: families, case-insensitive labels, and what is malformed" do
      parsed =
        parse(
          "x = 1 # mutare:ignore[integer, string:SENTINEL, Integer, in-teger, :x, " <>
            "string:, string:a b, string:a\tb, zz, arithmetic:x:y]"
        )

      assert [%Directive{filter: [{:integer, nil}, {:string, "sentinel"}]}] = parsed.directives

      assert parsed.warnings == [
               %{
                 code: :malformed_filter,
                 line: 1,
                 message: ~s(malformed ignore filter item "Integer")
               },
               %{
                 code: :malformed_filter,
                 line: 1,
                 message: ~s(malformed ignore filter item "in-teger")
               },
               %{
                 code: :malformed_filter,
                 line: 1,
                 message: ~s(malformed ignore filter item ":x")
               },
               %{
                 code: :malformed_filter,
                 line: 1,
                 message: ~s(malformed ignore filter item "string:")
               },
               %{
                 code: :malformed_filter,
                 line: 1,
                 message: ~s(malformed ignore filter item "string:a b")
               },
               %{
                 code: :malformed_filter,
                 line: 1,
                 message: ~S(malformed ignore filter item "string:a\tb")
               },
               %{
                 code: :unknown_family,
                 line: 1,
                 message: ~s(unknown operator family "zz" in ignore filter)
               }
             ]

      assert parsed.errors == [
               %{
                 code: :unknown_label,
                 line: 1,
                 message: ~s{unknown label "x:y" for arithmetic (known: +, -, *, /, div, rem)}
               }
             ]
    end

    test "a label on a family without variants names none; an empty filter warns" do
      parsed = parse("x = 1 # mutare:ignore[atom:x]\ny = 2 # mutare:ignore[ , ]")

      assert parsed.errors == [
               %{
                 code: :unknown_label,
                 line: 1,
                 message: ~s{unknown label "x" for atom (known: none)}
               }
             ]

      assert parsed.warnings == [
               %{code: :empty_filter, line: 2, message: "empty ignore filter matches nothing"}
             ]

      assert [%Directive{filter: []}, %Directive{filter: []}] = parsed.directives
    end
  end

  describe "parse/3 errors" do
    test "region errors, in line order, with their messages" do
      parsed =
        parse("""
        # mutare:ignore-end
        # mutare:ignore-start a
        # mutare:ignore-start b
        # juggernaut:ignore-end
        # mutare:ignore-end
        # juggernaut:ignore-start c
        """)

      assert parsed.errors == [
               %{
                 code: :unmatched_end,
                 line: 1,
                 message: "# mutare:ignore-end without a preceding mutare:ignore-start"
               },
               %{
                 code: :nested_region,
                 line: 3,
                 message:
                   "# mutare:ignore-start inside the region opened at line 2; regions do not nest"
               },
               %{
                 code: :unmatched_end,
                 line: 4,
                 message:
                   "# juggernaut:ignore-end cannot close the mutare:ignore-start region opened at line 2"
               },
               %{
                 code: :unterminated_region,
                 line: 6,
                 message: "# juggernaut:ignore-start is never closed"
               }
             ]
    end

    test "juggernaut:ignore needs a reason in every scope; its end marker does not" do
      parsed =
        parse("""
        x = 1 # juggernaut:ignore[integer]
        # juggernaut:ignore-file
        # juggernaut:ignore-start
        y = 2
        # juggernaut:ignore-end
        z = 3 # mutare:ignore
        """)

      assert parsed.errors == [
               %{
                 code: :missing_reason,
                 line: 1,
                 message: "# juggernaut:ignore needs a reason after the filter"
               },
               %{
                 code: :missing_reason,
                 line: 2,
                 message: "# juggernaut:ignore-file needs a reason after the filter"
               },
               %{
                 code: :missing_reason,
                 line: 3,
                 message: "# juggernaut:ignore-start needs a reason after the filter"
               }
             ]
    end

    test "an unknown verb in a prefix's namespace warns, its text trimmed" do
      parsed = parse("x = 1 # mutare:ingore   \ny = 2 # juggernaut:skip")

      assert parsed.warnings == [
               %{
                 code: :unknown_verb,
                 line: 1,
                 message: "# mutare:ingore: not a known mutare: directive"
               },
               %{
                 code: :unknown_verb,
                 line: 2,
                 message: "# juggernaut:skip: not a known juggernaut: directive"
               }
             ]
    end

    test "a prefix's namespace is up to its first colon, or the whole prefix" do
      assert [%{message: "# team:oops: not a known team: directive"}] =
               parse("x = 1 # team:oops", ["team:ignore:x"]).warnings

      assert [%{message: "# skipmutx: not a known skipmut directive"}] =
               parse("x = 1 # skipmutx", ["skipmut"]).warnings
    end
  end

  describe "resolve/4" do
    defp at(scope, comment_line, filter, range \\ {nil, nil}) do
      {first, last} = range

      directive(
        prefix: "mutare:ignore",
        scope: scope,
        comment_line: comment_line,
        first: first,
        last: last,
        filter: filter
      )
    end

    test "a label beats a family beats no filter, whatever the scope" do
      label = at(:file, 1, [{:integer, "zero"}])
      family = at(:line, 2, [{:integer, nil}], {5, nil})
      any = at(:line, 3, nil, {5, nil})

      assert Ignore.resolve([any, family, label], 5, :integer, "zero") == {2, label}
      assert Ignore.resolve([any, family], 5, :integer, "zero") == {1, family}

      assert Ignore.resolve([any, at(:file, 4, [{:integer, nil}])], 5, :integer, "zero") ==
               {1, at(:file, 4, [{:integer, nil}])}
    end

    test "a filter's best item counts, whatever its place" do
      both = at(:file, 1, [{:integer, nil}, {:integer, "zero"}])
      family = at(:line, 2, [{:integer, nil}], {5, nil})
      assert Ignore.resolve([family, both], 5, :integer, "zero") == {1, both}
    end

    test "then the narrowest scope, then the earliest comment, then the first given" do
      line = at(:line, 9, nil, {5, nil})
      region = at(:region, 1, nil, {1, 10})
      file = at(:file, 0, nil)

      assert Ignore.resolve([region, line], 5, :integer, nil) == {1, line}
      assert Ignore.resolve([file, region], 5, :integer, nil) == {1, region}

      early = at(:file, 1, nil)
      assert Ignore.resolve([at(:file, 3, nil), early], 5, :integer, nil) == {1, early}
      assert Ignore.resolve([early, early], 5, :integer, nil) == {0, early}
    end

    test "a region covers its first and last lines and nothing outside" do
      region = at(:region, 3, nil, {3, 7})

      for line <- [3, 7], do: assert(Ignore.resolve([region], line, :integer, nil) == {0, region})
      for line <- [2, 8], do: assert(Ignore.resolve([region], line, :integer, nil) == nil)
    end

    test "a label never matches a mutant without a variant; other families never match" do
      label = at(:file, 1, [{:integer, "zero"}])
      assert Ignore.resolve([label], 5, :integer, nil) == nil
      assert Ignore.resolve([at(:file, 1, [{:string, nil}])], 5, :integer, nil) == nil
    end
  end

  test "unused/2 names each unused directive by its marker" do
    directives = [
      at(:line, 1, nil),
      at(:region, 2, nil),
      %{at(:file, 3, nil) | prefix: "juggernaut:ignore"}
    ]

    assert Ignore.unused(directives, MapSet.new([0])) == [
             %{code: :unused, line: 2, message: "# mutare:ignore-start ignores nothing"},
             %{code: :unused, line: 3, message: "# juggernaut:ignore-file ignores nothing"}
           ]

    assert [%{message: "# mutare:ignore ignores nothing"}] =
             Ignore.unused(directives, MapSet.new([1, 2]))
  end

  test "to_mutant_ignore/1 writes the filter as it reads" do
    directive = %{at(:line, 4, [{:integer, nil}, {:string, "sentinel"}]) | reason: "why"}

    assert Ignore.to_mutant_ignore(directive) == %{
             prefix: "mutare:ignore",
             scope: :line,
             filter: ["integer", "string:sentinel"],
             reason: "why",
             line: 4
           }

    assert Ignore.to_mutant_ignore(at(:file, 1, nil)).filter == []
  end
end
