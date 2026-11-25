defmodule Juggernaut.IgnoreTest do
  use Juggernaut.UnitCase, async: true

  import Juggernaut.MutatorHelpers

  alias Juggernaut.Ignore
  alias Juggernaut.Ignore.Directive

  # The mutants of `code` (in module T) as {line, operator, variant, ignore filter/reason}.
  defp ignored(code, families) do
    result = code |> module() |> mutate(families: families)

    mutants =
      for m <- result.mutants do
        {Juggernaut.Mutant.line(m), m.operator, m.variant,
         m.ignore && {m.ignore.scope, m.ignore.reason}}
      end

    %{mutants: mutants, errors: codes(result.errors), warnings: codes(result.warnings)}
  end

  defp codes(issues), do: Enum.map(issues, &{&1.code, &1.line})

  describe "scopes" do
    test "a comment after code covers its own line" do
      code = "def f(a), do: a + 1 # mutare:ignore[arithmetic] adding is fine"

      assert ignored(code, [:arithmetic]).mutants == [
               {2, :arithmetic, "-", {:line, "adding is fine"}}
             ]
    end

    test "a comment on its own line covers the next code line, reading through comments" do
      code = """
      # mutare:ignore
      # another comment
      def f(a), do: a + 1
      def g(a), do: a + 1
      """

      assert ignored(code, [:arithmetic]).mutants == [
               {4, :arithmetic, "-", {:line, ""}},
               {5, :arithmetic, "-", nil}
             ]
    end

    test "a blank line ends the search: the directive ignores nothing and warns" do
      code = "# mutare:ignore\n\ndef f(a), do: a + 1"

      assert %{mutants: [{4, :arithmetic, "-", nil}], warnings: [unused: 2]} =
               ignored(code, [:arithmetic])
    end

    test "a region covers the lines between its markers, both included" do
      code = """
      def f(a), do: a + 1
      # juggernaut:ignore-start covered by the integration suite
      def g(a), do: a + 2
      # juggernaut:ignore-end
      def h(a), do: a + 3
      """

      assert ignored(code, [:arithmetic]).mutants == [
               {2, :arithmetic, "-", nil},
               {4, :arithmetic, "-", {:region, "covered by the integration suite"}},
               {6, :arithmetic, "-", nil}
             ]
    end

    test "a file directive covers every line" do
      code = "# mutare:ignore-file generated\ndef f(a), do: a + 1\ndef g(a), do: a - 1"

      assert Enum.all?(
               ignored(code, [:arithmetic]).mutants,
               &match?({_, _, _, {:file, "generated"}}, &1)
             )
    end

    test "a directive on an earlier line of a multi-line expression ignores nothing" do
      code = """
      def f(a) do
        a # mutare:ignore
        |> g(1 + 2)
      end
      """

      assert %{mutants: [{4, :arithmetic, "-", nil}], warnings: [unused: 3]} =
               ignored(code, [:arithmetic])
    end
  end

  describe "filters and precedence" do
    test "a family filter matches its family only; a label its variant, case-insensitively" do
      code = """
      # mutare:ignore[integer:PRED] boundary
      def f, do: 5
      """

      assert ignored(code, [:integer, :return_value]).mutants == [
               {3, :integer, "succ", nil},
               {3, :integer, "pred", {:line, "boundary"}},
               {3, :integer, "zero", nil}
             ]
    end

    test "the most specific filter wins, then the narrowest scope" do
      code = """
      # mutare:ignore-file[integer] whole file
      # mutare:ignore-start[integer] region
      # mutare:ignore[integer:zero] the line
      def f, do: 5
      # mutare:ignore-end
      # mutare:ignore-start any
      def g, do: 6
      # mutare:ignore-end
      """

      assert ignored(code, [:integer]).mutants == [
               {5, :integer, "succ", {:region, "region"}},
               {5, :integer, "pred", {:region, "region"}},
               {5, :integer, "zero", {:line, "the line"}},
               {8, :integer, "succ", {:file, "whole file"}},
               {8, :integer, "pred", {:file, "whole file"}},
               {8, :integer, "zero", {:file, "whole file"}}
             ]
    end

    test "Mutare's multi-family filters, as notbot writes them" do
      code =
        "def f(a), do: {:ok, a} # mutare:ignore[convention, atom, tuple, return_value] reply shape"

      result = ignored(code, [:convention, :tuple, :return_value])
      assert Enum.all?(result.mutants, &match?({2, _, _, {:line, "reply shape"}}, &1))
      assert result.warnings == []
    end

    test "configured prefixes: a prefix not listed is just a comment" do
      code = "def f(a), do: a + 1 # mutare:ignore"

      result =
        code |> module() |> mutate(families: [:arithmetic], prefixes: ["juggernaut:ignore"])

      assert [%{ignore: nil}] = result.mutants
    end
  end

  describe "errors and warnings" do
    test "unpaired, nested and unterminated regions are errors" do
      assert ignored("# mutare:ignore-end\ndef f, do: 1", [:integer]).errors == [unmatched_end: 2]

      nested = "# mutare:ignore-start\n# mutare:ignore-start\ndef f, do: 1\n# mutare:ignore-end"
      assert ignored(nested, [:integer]).errors == [nested_region: 3]

      assert ignored("# mutare:ignore-start\ndef f, do: 1", [:integer]).errors == [
               unterminated_region: 2
             ]
    end

    test "an end marker of another prefix does not close a region" do
      code = """
      # juggernaut:ignore-start generated
      def f, do: 1
      # mutare:ignore-end
      def g, do: 2
      # juggernaut:ignore-end
      def h, do: 3
      """

      result = ignored(code, [:integer])
      assert result.errors == [unmatched_end: 4]

      # The region runs to its own end marker: g is ignored too, h is not.
      ignored_lines = for {line, _op, _v, ignore} <- result.mutants, ignore, uniq: true, do: line
      assert ignored_lines == [3, 5]
      assert Enum.any?(result.mutants, &match?({7, _op, _v, nil}, &1))
    end

    test "an unknown label of a known family is an error" do
      assert ignored("def f, do: 1 # mutare:ignore[integer:nope]", [:integer]).errors == [
               unknown_label: 2
             ]

      assert ignored("def f, do: :a # mutare:ignore[atom:x]", [:atom]).errors == [
               unknown_label: 2
             ]
    end

    test "a juggernaut:ignore directive needs a reason; mutare:ignore does not" do
      assert ignored("def f, do: 1 # juggernaut:ignore[integer]", [:integer]).errors == [
               missing_reason: 2
             ]

      assert ignored("def f, do: 1 # juggernaut:ignore[integer] count", [:integer]).errors == []
      assert ignored("def f, do: 1 # mutare:ignore[integer]", [:integer]).errors == []
    end

    test "unknown families, malformed and empty filters and misspelt verbs warn" do
      assert ignored("def f, do: 1 # mutare:ignore[nope]", [:integer]).warnings == [
               unknown_family: 2,
               unused: 2
             ]

      assert ignored("def f, do: 1 # mutare:ignore[In-teger]", [:integer]).warnings == [
               malformed_filter: 2,
               unused: 2
             ]

      assert ignored("def f, do: 1 # mutare:ignore[]", [:integer]).warnings == [
               empty_filter: 2,
               unused: 2
             ]

      assert ignored("def f, do: 1 # mutare:ingore", [:integer]).warnings == [unknown_verb: 2]

      assert ignored("def f, do: 1 # mutare:ignore-lines", [:integer]).warnings == [
               unknown_verb: 2
             ]

      assert ignored("def f, do: 1 # not a mutare:ignore", [:integer]).warnings == []
    end
  end

  describe "parse/3 and resolve/4" do
    test "parse returns directives with their lines" do
      lines = ["def f, do: 1 # juggernaut:ignore[integer:succ] why"]
      comments = [%{line: 1, column: 14, text: "# juggernaut:ignore[integer:succ] why"}]

      assert %{directives: [%Directive{} = directive], errors: [], warnings: []} =
               Ignore.parse(lines, comments, ["juggernaut:ignore"])

      assert directive.scope == :line
      assert directive.first == 1
      assert directive.filter == [{:integer, "succ"}]
      assert directive.reason == "why"
      assert Ignore.resolve([directive], 1, :integer, "succ") == {0, directive}
      assert Ignore.resolve([directive], 1, :integer, "pred") == nil
      assert Ignore.resolve([directive], 2, :integer, "succ") == nil

      assert Ignore.to_mutant_ignore(directive) == %{
               prefix: "juggernaut:ignore",
               scope: :line,
               filter: ["integer:succ"],
               reason: "why",
               line: 1
             }
    end
  end
end
