defmodule Juggernaut.Diff do
  @moduledoc """
  Where a site is in the original text, and the mutant as a patch of that text
  (design notes §6, `docs/dependencies/sourceror.md`).

  The diff is never rendered output compared with the raw file: the original lines are
  patched over the site's range with the rendered replacement, so everything outside the
  site keeps its spelling.

  Three of Sourceror's range defects are corrected here:

    * a node written in parentheses is ranged over them; its replacement is wrapped in
      parentheses too, so the patch keeps them;
    * a string or sigil with an escaped delimiter is ranged one column short per escape;
      its end is found by scanning the original text;
    * an operator whose last operand is a multi-line string, charlist or sigil is ranged
      past that operand; it ends where the operand ends.

  A replacement starting with a sign that would follow a sign in the text (the literal
  under a unary minus) is written in parentheses (`separate_sign/3`).

  The fourth defect (an anonymous call such as `(fn x -> x end).(1)` ranged from inside the
  callee's parentheses) is not corrected: such sites keep Sourceror's range.
  """

  alias Juggernaut.Mutator.AST

  @type position :: {pos_integer(), pos_integer()}
  @type range :: %{start: position(), end: position()}

  @pairs %{"(" => ")", "[" => "]", "{" => "}", "<" => ">"}

  @doc "The corrected range of `node` in `lines` (the file split on newlines), or `:error`."
  @spec range(Macro.t(), [String.t()]) :: {:ok, range()} | :error
  def range(node, lines) do
    case Sourceror.get_range(node) do
      %{start: start, end: stop} ->
        start = node |> infix_start({start[:line], start[:column]}) |> outer_start(node, lines)

        stop =
          literal_end(node, lines, start) || outer_end({stop[:line], stop[:column]}, node, lines)

        {:ok, node |> parens(%{start: start, end: stop}) |> paren_block(node, lines)}

      nil ->
        :error
    end
  end

  # `(not y)` is a block holding the expression, with no position of its own: widen its
  # range to the parentheses found around the expression in the text.
  defp paren_block(range, {:__block__, meta, [{_f, _m, _a}]}, lines) when is_list(meta) do
    with false <- Keyword.has_key?(meta, :line),
         {:ok, "(", open} <- previous_char(lines, range.start),
         {:ok, ")", {line, column}} <- next_char(lines, range.end) do
      %{start: open, end: {line, column + 1}}
    else
      _other -> range
    end
  end

  defp paren_block(range, _node, _lines), do: range

  # The first non-blank character before `{line, column}` and its position.
  defp previous_char(lines, {line, column}) do
    before = lines |> Enum.at(line - 1, "") |> String.codepoints() |> Enum.take(column - 1)

    case before
         |> Enum.with_index(1)
         |> Enum.reverse()
         |> Enum.drop_while(fn {c, _i} -> c in [" ", "\t"] end) do
      [{char, i} | _rest] ->
        {:ok, char, {line, i}}

      [] when line > 1 ->
        previous_char(lines, {line - 1, String.length(Enum.at(lines, line - 2, "")) + 1})

      [] ->
        :error
    end
  end

  # The first non-blank character at or after `{line, column}` and its position.
  defp next_char(lines, {line, column}) do
    case Enum.at(lines, line - 1) do
      nil ->
        :error

      text ->
        text
        |> String.codepoints()
        |> Enum.with_index(1)
        |> Enum.drop(column - 1)
        |> Enum.drop_while(fn {c, _i} -> c in [" ", "\t"] end)
        |> next_found(lines, line)
    end
  end

  defp next_found([{char, i} | _rest], _lines, line), do: {:ok, char, {line, i}}
  defp next_found([], lines, line), do: next_char(lines, {line + 1, 1})

  # A variable or literal written in parentheses (`(true)`) is ranged inside them;
  # an operator in parentheses is ranged over them. Both are widened to the parentheses.
  defp parens({_form, meta, _args}, range) when is_list(meta) do
    with [_ | _] = parens <- Keyword.get(meta, :parens),
         line when is_integer(line) <- parens[:line],
         [_ | _] = closing <- parens[:closing] do
      %{
        start: min(range.start, {line, parens[:column]}),
        end: max(range.end, {closing[:line], closing[:column] + 1})
      }
    else
      _other -> range
    end
  end

  defp parens(_node, range), do: range

  # An operator whose first or last operand is written in parentheses (`a and (b)`) is
  # ranged without them; widen it to its operands' own ranges, which include them.
  defp outer_start(start, {form, _meta, [first | _rest]}, lines) when is_atom(form) do
    if operator?(form), do: min(start, edge(first, :start, start, lines)), else: start
  end

  defp outer_start(start, _node, _lines), do: start

  # An operator ends where its last operand ends. Sourceror ranges an operator whose last
  # operand is a multi-line string, charlist or sigil past that operand's end (over the
  # `, 2]` that follows `x == "a\nb"`), so the operand's corrected end is taken as is.
  defp outer_end(stop, {form, _meta, [_ | _] = args}, lines) when is_atom(form) do
    last = List.last(args)

    cond do
      not operator?(form) -> stop
      delimited?(last) -> edge(last, :end, stop, lines)
      true -> max(stop, edge(last, :end, stop, lines))
    end
  end

  defp outer_end(stop, _node, _lines), do: stop

  defp operator?(form), do: Macro.operator?(form, 2) or Macro.operator?(form, 1)

  defp edge(node, side, default, lines) do
    case range(node, lines) do
      {:ok, range} -> Map.fetch!(range, side)
      :error -> default
    end
  end

  # `a not in b` is `not(a in b)`, ranged from the `not`: start at `a` instead.
  defp infix_start({:not, _meta, [{:in, _m, [left, _right]}]}, start) do
    case Sourceror.get_range(left) do
      %{start: left_start} -> min(start, {left_start[:line], left_start[:column]})
      nil -> start
    end
  end

  defp infix_start(_node, start), do: start

  @doc "The text of `lines` over `range`."
  @spec slice([String.t()], range()) :: String.t()
  def slice(lines, %{start: {l1, c1}, end: {l2, c2}}) do
    selected = Enum.slice(lines, (l1 - 1)..(l2 - 1)//1)

    case selected do
      [one] ->
        one |> String.codepoints() |> Enum.slice((c1 - 1)..(c2 - 2)//1) |> Enum.join()

      [first | rest] ->
        {middle, [last]} = Enum.split(rest, -1)
        head = first |> String.codepoints() |> Enum.drop(c1 - 1) |> Enum.join()
        tail = last |> String.codepoints() |> Enum.take(c2 - 1) |> Enum.join()
        Enum.join([head | middle] ++ [tail], "\n")
    end
  end

  @doc """
  The replacement text for `node`'s range: `rendered`, wrapped in parentheses when the
  range includes parentheses written around the node.
  """
  @spec replacement_text(Macro.t(), String.t(), String.t()) :: String.t()
  def replacement_text({_form, meta, _args}, original, rendered) when is_list(meta) do
    if Keyword.has_key?(meta, :parens) and String.starts_with?(original, "(") and
         String.ends_with?(original, ")") and rendered != "",
       do: "(" <> rendered <> ")",
       else: rendered
  end

  def replacement_text(_node, _original, rendered), do: rendered

  @doc """
  `text` in parentheses when it starts with a sign and the character just before
  `range` is one: the literal under `-0.05` is `0.05`, and its replacement `-0.95`
  written there would read `--0.95`, which does not parse. `-(-0.95)` is the mutant.
  """
  @spec separate_sign(String.t(), [String.t()], range()) :: String.t()
  def separate_sign(text, lines, %{start: {line, column}}) when column > 1 do
    before = lines |> Enum.at(line - 1, "") |> String.codepoints() |> Enum.at(column - 2)

    if before in ["-", "+"] and String.starts_with?(text, ["-", "+"]),
      do: "(" <> text <> ")",
      else: text
  end

  def separate_sign(text, _lines, _range), do: text

  @doc "`lines` with `range` replaced by `text` (later lines re-indented as the first)."
  @spec patch([String.t()], range(), String.t()) :: [String.t()]
  def patch(lines, %{start: {l1, _c1}, end: {l2, _c2}} = range, text) do
    {before, rest} = Enum.split(lines, l1 - 1)
    {_old, after_lines} = Enum.split(rest, l2 - l1 + 1)
    before ++ patched_lines(lines, range, text) ++ after_lines
  end

  defp patched_lines(lines, %{start: {l1, c1}, end: {l2, c2}}, text) do
    first = Enum.at(lines, l1 - 1)
    last = Enum.at(lines, l2 - 1)
    prefix = first |> String.codepoints() |> Enum.take(c1 - 1) |> Enum.join()
    suffix = last |> String.codepoints() |> Enum.drop(c2 - 1) |> Enum.join()
    indent = first |> String.codepoints() |> Enum.take_while(&(&1 in [" ", "\t"])) |> Enum.join()
    body = text |> String.split("\n") |> indent_rest(indent) |> Enum.join("\n")
    new = prefix <> body <> suffix

    if String.trim(new) == "", do: [], else: String.split(new, "\n")
  end

  defp indent_rest([first | rest], indent),
    do: [first | Enum.map(rest, &if(&1 == "", do: &1, else: indent <> &1))]

  @doc """
  A unified diff of one hunk: the lines `range` covers, before and after `text` replaces
  it. `@@ -L +L @@` when one line is replaced by one.
  """
  @spec unified([String.t()], range(), String.t()) :: String.t()
  def unified(lines, %{start: {l1, _c1}, end: {l2, _c2}} = range, text) do
    old = Enum.slice(lines, (l1 - 1)..(l2 - 1)//1)
    new = patched_lines(lines, range, text)

    IO.iodata_to_binary([
      "@@ -",
      span(l1, length(old)),
      " +",
      span(l1, length(new)),
      " @@\n",
      Enum.map(old, &["-", &1, "\n"]),
      Enum.map(new, &["+", &1, "\n"])
    ])
  end

  defp span(line, 1), do: Integer.to_string(line)
  defp span(line, count), do: "#{line},#{count}"

  # Literal ends --------------------------------------------------------------------------

  defp literal_end({form, meta, _args} = node, lines, {line, column}) when is_list(meta) do
    with delimiter when is_binary(delimiter) <- Keyword.get(meta, :delimiter),
         true <- string_like?(form, node) do
      if String.length(delimiter) == 3,
        do: heredoc_end(lines, line, delimiter, sigil?(form)),
        else: scanned_end(lines, line, column, delimiter, sigil?(form))
    else
      _other -> nil
    end
  end

  defp literal_end(_node, _lines, _start), do: nil

  # A string, charlist or sigil, whose end `literal_end/3` finds in the text, or an
  # operator ending in one (`a <> "b\nc"`).
  defp delimited?({form, meta, args} = node) when is_list(meta) do
    cond do
      is_binary(Keyword.get(meta, :delimiter)) ->
        string_like?(form, node)

      is_atom(form) and is_list(args) and args != [] and operator?(form) ->
        delimited?(List.last(args))

      true ->
        false
    end
  end

  defp delimited?(_node), do: false

  defp scanned_end(lines, line, column, delimiter, sigil?) do
    lines
    |> Enum.drop(line - 1)
    |> Enum.map(&String.codepoints/1)
    |> scan_start(column, sigil?)
    |> scan(delimiter, line, sigil?)
  end

  # A heredoc ends at the first later line whose text starts with the delimiter.
  defp heredoc_end(lines, line, delimiter, sigil?) do
    lines
    |> Enum.with_index(1)
    |> Enum.drop(line)
    |> Enum.find(fn {text, _n} -> String.starts_with?(String.trim_leading(text), delimiter) end)
    |> case do
      {text, n} ->
        chars = String.codepoints(text)
        column = length(Enum.take_while(chars, &(&1 in [" ", "\t"]))) + 4
        {n, column + if(sigil?, do: modifiers(chars, column - 1), else: 0)}

      nil ->
        nil
    end
  end

  defp string_like?(:<<>>, _node), do: true
  defp string_like?(:__block__, node), do: AST.literal?(node, &(is_binary(&1) or is_list(&1)))
  defp string_like?(form, _node) when is_atom(form), do: sigil?(form)
  defp string_like?(_form, _node), do: false

  defp sigil?(form) when is_atom(form), do: String.starts_with?(Atom.to_string(form), "sigil_")
  defp sigil?(_form), do: false

  # Positions the scan just after the opening delimiter: `{lines, line_offset, column}`.
  defp scan_start([first | _rest] = lines, column, sigil?) do
    skip = if sigil?, do: 2 + sigil_name_length(Enum.drop(first, column)), else: 1
    {lines, 0, column + skip}
  end

  defp scan_start([], _column, _sigil?), do: nil

  defp sigil_name_length(chars), do: chars |> Enum.take_while(&letter?/1) |> length()

  defp scan(nil, _delimiter, _line, _sigil?), do: nil

  defp scan({lines, offset, column}, delimiter, line, sigil?) do
    closing = Map.get(@pairs, delimiter, delimiter)

    case walk(lines, offset, column, closing, 0) do
      {:ok, end_offset, end_column} ->
        modifiers = if sigil?, do: modifiers(Enum.at(lines, end_offset), end_column), else: 0
        {line + end_offset, end_column + 1 + modifiers}

      :error ->
        nil
    end
  end

  # `column` is 1-based and points at the character to read next.
  defp walk(lines, offset, column, closing, depth) do
    case Enum.at(lines, offset) do
      nil -> :error
      chars -> step(lines, offset, column, chars, closing, depth)
    end
  end

  defp step(lines, offset, column, chars, closing, depth) do
    case Enum.drop(chars, column - 1) do
      [] -> walk(lines, offset + 1, 1, closing, depth)
      ["\\", _escaped | _rest] -> walk(lines, offset, column + 2, closing, depth)
      ["#", "{" | _rest] -> walk(lines, offset, column + 2, closing, depth + 1)
      ["{" | _rest] when depth > 0 -> walk(lines, offset, column + 1, closing, depth + 1)
      ["}" | _rest] when depth > 0 -> walk(lines, offset, column + 1, closing, depth - 1)
      [^closing | _rest] when depth == 0 -> {:ok, offset, column}
      [_char | _rest] -> walk(lines, offset, column + 1, closing, depth)
    end
  end

  defp modifiers(chars, column), do: chars |> Enum.drop(column) |> sigil_name_length()

  defp letter?(char), do: char =~ ~r/\A[A-Za-z0-9]\z/
end
