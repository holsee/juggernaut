defmodule Juggernaut.Columns do
  @moduledoc """
  Where a node or a token of the parsed code is in the text, in columns counted in
  characters (graphemes), as `Juggernaut.Diff`, `Juggernaut.Schemata.Text` and a mutant's
  location count them (HOL-601).

  Elixir counts a character of several codepoints as one column inside a string, a sigil
  or a quoted atom (an emoji, a combined letter), and as several inside a name (most
  names in Devanagari or Thai) and in a few strings, such as one that starts with a
  combining mark. So on a line where the two counts differ, a parsed column can mean two
  places, or one between them. Such a range is taken only when its text parses to the node
  again, read in characters first, then in codepoints, and when the same text does not
  stand twice between the two readings. Else it is `:unclear`: the caller leaves the mutant
  out, as a wrong place can still compile and give a wrong verdict.

  On any other line the column is taken as it is.
  """

  @type position :: {pos_integer(), pos_integer()}
  @type range :: %{start: position(), end: position()}

  @doc """
  The range of `node` in `lines`. `read` gives it from lines, by the parser's columns: it
  is called with `lines`, and with lines of one codepoint a character where that is needed.
  """
  @spec range(Macro.t(), [String.t()], ([String.t()] -> {:ok, range()} | :error)) ::
          {:ok, range()} | :error | :unclear
  def range(node, lines, read) do
    with {:ok, %{start: {first, _c1}, end: {last, _c2}} = chars} <- read.(lines) do
      if Enum.all?([first, last], &even?(line(lines, &1))),
        do: {:ok, chars},
        else: settle(node, lines, chars, read)
    end
  end

  @doc "The place of `token`, which the parser puts at `position`, in `lines`."
  @spec token([String.t()], position(), String.t()) :: {:ok, position()} | :unclear
  def token(lines, {number, column} = position, token) do
    line = line(lines, number)

    if even?(line) do
      {:ok, position}
    else
      case standing(line, token, characters(line, column), column) do
        [found] -> {:ok, {number, found}}
        _none_or_several -> :unclear
      end
    end
  end

  defp settle(node, lines, chars, read) do
    points =
      case read.(Enum.map(lines, &one_codepoint_each/1)) do
        {:ok, range} -> in_characters(lines, range)
        :error -> chars
      end

    if points == chars,
      do: {:ok, chars},
      else:
        chars
        |> readings(points)
        |> Enum.find(&holds?(&1, node, lines))
        |> sure(lines, chars, points)
  end

  # Both starts, each with the ends between the two readings, shortest first: a longer text
  # can be the node and a `;` or a comment. The parser gives where a name starts, and its
  # end is that column and the name's length in characters, so it can lie between the two.
  defp readings(chars, points) do
    stops =
      case {points.end, chars.end} do
        {{line, from}, {line, to}} when from <= to -> for column <- from..to, do: {line, column}
        ends -> Tuple.to_list(ends)
      end

    for start <- [chars.start, points.start], stop <- stops, do: %{start: start, end: stop}
  end

  # The range found, unless the same text stands at another place it may have meant.
  defp sure(nil, _lines, _chars, _points), do: :unclear

  defp sure(range, lines, %{start: {_line, to}}, %{start: {number, from}}) do
    text = lines |> slice(range) |> String.split("\n") |> hd()

    if match?([_once], standing(line(lines, number), text, from, to)),
      do: {:ok, range},
      else: :unclear
  end

  # Whether the text of `range` is `node`, with nothing before it.
  defp holds?(%{start: start, end: stop} = range, node, lines) when start < stop do
    text = slice(lines, range)
    not String.starts_with?(text, [" ", "\t", ";"]) and reads_as?(text, node)
  end

  defp holds?(_range, _node, _lines), do: false

  # The text parses to the node itself. A keyword key (`a:`) is no code of its own, so it
  # is read as the key of a list.
  defp reads_as?(text, node) do
    case Sourceror.parse_string(text) do
      {:ok, parsed} -> Enum.any?(itself(parsed), &same?(&1, node))
      {:error, _reason} -> key?(text, node)
    end
  end

  defp key?(text, node) do
    case Sourceror.parse_string("[" <> text <> " 0]") do
      {:ok, {:__block__, _meta, [[{key, value}]]}} -> strip(value) == 0 and same?(key, node)
      _other -> false
    end
  end

  # `a not in b`, which is also the text of the `a in b` in it.
  defp itself({:not, _meta, [{:in, _m, _args} = one]} = parsed), do: [parsed, one]
  defp itself(parsed), do: [parsed]

  # A text in parentheses is the node only when the node is in them: `(a + 1)` in
  # `f(a + 1)` is not `a + 1`.
  defp same?(read, node), do: strip(read) == strip(node) and (parens?(node) or not parens?(read))

  # Elixir keeps no `parens` on `(not a)` or `(!a)`: it reads each as a block with no `line`.
  defp parens?({:__block__, meta, [{op, _m, [_arg]}]}) when op in [:not, :!] and is_list(meta),
    do: not Keyword.has_key?(meta, :line)

  defp parens?({_form, meta, _args}) when is_list(meta), do: Keyword.has_key?(meta, :parens)
  defp parens?(_node), do: false

  # The code without its metadata and the blocks Sourceror puts around literals.
  defp strip({:__block__, _meta, [one]}), do: strip(one)
  # `Enum.reverse` is not the text of `Enum.reverse()`: a call keeps whether it has
  # parentheses.
  defp strip({form, meta, args}) when is_list(meta) and is_list(args),
    do: {strip(form), Keyword.get(meta, :no_parens, false), strip(args)}

  defp strip({form, _meta, args}), do: {strip(form), strip(args)}
  defp strip({left, right}), do: {:pair, strip(left), strip(right)}
  defp strip(list) when is_list(list), do: Enum.map(list, &strip/1)
  defp strip(other), do: other

  @doc "The text of `lines` over `range`."
  @spec slice([String.t()], range()) :: String.t()
  def slice(lines, %{start: {l1, c1}, end: {l2, c2}}) do
    case Enum.slice(lines, (l1 - 1)..(l2 - 1)//1) do
      [one] ->
        String.slice(one, (c1 - 1)..(c2 - 2)//1)

      [first | rest] ->
        {middle, [last]} = Enum.split(rest, -1)
        Enum.join([rest(first, c1) | middle] ++ [String.slice(last, 0, c2 - 1)], "\n")
    end
  end

  # The columns of `line` from `from` to `to` where `text` stands.
  defp standing(line, text, from, to),
    do: Enum.filter(from..to//1, &String.starts_with?(rest(line, &1), text))

  defp rest(line, column), do: String.slice(line, (column - 1)..-1//1)
  defp line(lines, number), do: Enum.at(lines, number - 1, "")

  # A range whose columns are in codepoints, in characters.
  defp in_characters(lines, %{start: {first, from}, end: {last, to}}) do
    %{
      start: {first, lines |> line(first) |> characters(from)},
      end: {last, lines |> line(last) |> characters(to)}
    }
  end

  defp characters(line, column),
    do:
      (line |> String.codepoints() |> Enum.take(column - 1) |> Enum.join() |> String.length()) + 1

  # Whether both counts of `line` are the same.
  defp even?(line), do: ascii?(line) or String.length(line) == length(String.codepoints(line))

  defp ascii?(<<byte, rest::binary>>) when byte < 128, do: ascii?(rest)
  defp ascii?(rest), do: rest == ""

  # `line` with each codepoint that could join its neighbours as a letter that does not.
  defp one_codepoint_each(line) do
    if even?(line),
      do: line,
      else:
        for(<<point::utf8 <- line>>, into: "", do: if(point < 128, do: <<point>>, else: "\u00E9"))
  end
end
