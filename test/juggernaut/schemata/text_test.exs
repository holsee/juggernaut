defmodule Juggernaut.Schemata.TextTest do
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Schemata.Text

  describe "offset/2" do
    test "counts the columns the parser and spans/1 do, after combined characters too" do
      for string <- ["ee", "é", "❤️", "\u{1F468}‍\u{1F469}"] do
        source = ~s({"#{string}", x})
        {:ok, {_string, {:x, meta, nil}}} = Code.string_to_quoted(source, columns: true)
        before = ~s({"#{string}", )

        assert Text.offset(Text.new(source), {1, meta[:column]}) == {:ok, byte_size(before)}

        assert [%{start: {1, column}}] = Text.spans([{before, nil}, {"x", {:branch, [1]}}])
        assert column == meta[:column]
      end
    end

    test "counts columns in characters and lines by their bytes" do
      text = Text.new("é = 1\nab\n")
      assert Text.offset(text, {1, 1}) == {:ok, 0}
      assert Text.offset(text, {1, 2}) == {:ok, 2}
      assert Text.offset(text, {2, 1}) == {:ok, 7}
      # One past the last character: an exclusive end.
      assert Text.offset(text, {2, 3}) == {:ok, 9}
    end

    test "is an error outside the text" do
      text = Text.new("ab\n")
      assert Text.offset(text, {2, 2}) == :error
      assert Text.offset(text, {1, 5}) == :error
      assert Text.offset(text, {9, 1}) == :error
      assert Text.range_offsets(text, %{start: {1, 3}, end: {1, 1}}) == :error
    end

    test "range_offsets/2 gives both ends of a mutant location" do
      assert Text.range_offsets(Text.new("a + b"), %{start: {1, 1}, end: {1, 6}}) == {:ok, {0, 5}}
    end
  end

  describe "render/5" do
    test "a wrap keeps the original between its chunks, with nested edits applied" do
      text = Text.new("f(a + b)")
      outer = {:wrap, 2, 7, [{"<", {:group, [1]}}], [{">", {:group, [1]}}], {:group, [1]}}
      inner = {:wrap, 6, 7, [{"[", {:group, [2]}}], [{"]", {:group, [2]}}], {:group, [2]}}

      chunks = Text.render_all(text, [inner, outer])
      assert Text.to_binary(chunks) == "f(<a + [b]>)"
      assert {"a + ", {:group, [1]}} in chunks
      assert {"b", {:group, [2]}} in chunks
    end

    test "a replace drops the edits inside it; a zero-width replace inserts" do
      text = Text.new("abcdef")
      inner = {:wrap, 2, 3, [{"(", nil}], [{")", nil}], nil}

      edits = [{:replace, 1, 4, [{"X", nil}]}, inner, {:replace, 6, 6, [{"!", nil}]}]
      assert text |> Text.render_all(edits) |> Text.to_binary() == "aXef!"
    end

    test "a region gives its gaps an owner and keeps what it holds" do
      text = Text.new("def f, do: 1")
      edits = [{:region, 0, 12, {:group, [3]}}, {:replace, 0, 3, [{"defp", {:group, [3]}}]}]
      chunks = Text.render_all(text, edits)

      assert Text.to_binary(chunks) == "defp f, do: 1"
      assert chunks == [{"defp", {:group, [3]}}, {" f, do: 1", {:group, [3]}}]
    end

    test "renders a slice only" do
      text = Text.new("0123456789")

      assert text |> Text.render([{:replace, 3, 4, [{"x", nil}]}], 2, 6) |> Text.to_binary() ==
               "2x45"
    end

    test "crossing edits are refused" do
      text = Text.new("abcdef")

      assert_raise ArgumentError, ~r/overlap/, fn ->
        Text.render_all(text, [{:replace, 0, 3, []}, {:replace, 2, 5, []}])
      end
    end
  end

  describe "spans/1 and blame/2" do
    setup do
      chunks = [
        {"a = ", nil},
        {"(case s do 0 -> (", {:group, [1, 2]}},
        {"x", {:group, [1, 2]}},
        {"); 1 -> (", {:group, [1, 2]}},
        {"y", {:branch, [1]}},
        {"); 2 -> (", {:group, [1, 2]}},
        {"z\nw", {:branch, [2]}},
        {") end)", {:group, [1, 2]}},
        {"\nb", nil}
      ]

      %{spans: Text.spans(chunks)}
    end

    test "spans place owned chunks by line and column", %{spans: spans} do
      assert %{start: {1, 5}, stop: {1, 22}, owner: {:group, [1, 2]}} = hd(spans)
      assert %{start: {1, 42}, stop: {2, 2}, owner: {:branch, [2]}} = Enum.at(spans, 5)
      refute Enum.any?(spans, &is_nil(&1.owner))
    end

    test "a position blames the owner of the chunk there", %{spans: spans} do
      assert Text.blame(spans, {1, 32}) == [1]
      assert Text.blame(spans, {1, 31}) == [1, 2]
      assert Text.blame(spans, {1, 22}) == [1, 2]
      assert Text.blame(spans, {2, 1}) == [2]
    end

    test "a bare line blames its branches, else its groups; code as written blames none",
         %{spans: spans} do
      assert Text.blame(spans, 1) == [1, 2]
      assert Text.blame(spans, 2) == [2]
      assert Text.blame(spans, 3) == []
      assert Text.blame(spans, {3, 1}) == []
    end
  end
end
