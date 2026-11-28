defmodule Juggernaut.Plan.Hunks do
  @moduledoc """
  Changed lines from `git diff -U0` output, and which function clauses they touch
  (design notes §3 `--since`, plan I11).

  Only the new side of each hunk counts: `@@ -a,b +c,d @@` changes lines `c..c+d-1` of
  the new file. A hunk that only deletes (`d = 0`) touches the lines on both sides of
  the deletion (`c` and `c + 1`), so removing code inside a clause selects that clause.
  A deleted file (`+++ /dev/null`) has no lines. A header whose new side is not
  `c` or `c,d` (digits) adds nothing.
  """

  @type t :: %{String.t() => MapSet.t(pos_integer())}

  @escapes %{?a => 7, ?b => 8, ?t => 9, ?n => 10, ?v => 11, ?f => 12, ?r => 13}

  @doc "Changed lines per file (paths as git prints them after `b/`, unquoted)."
  @spec parse(String.t()) :: t()
  def parse(diff) do
    diff
    |> String.split("\n")
    |> Enum.reduce({true, nil, %{}}, &line/2)
    |> elem(2)
  end

  # The state is `{header?, file, acc}`. A file's `+++` header is read once, before its
  # first hunk, so an added line that reads `++ b/x` is never taken for one.
  defp line("diff " <> _rest, {_header?, _file, acc}), do: {true, nil, acc}
  defp line("+++ " <> name, {true, _file, acc}), do: file(name(name), acc)

  defp line("@@ " <> header, {_header?, file, acc}) when is_binary(file),
    do: {false, file, add(acc, file, hunk_lines(header))}

  defp line(_other, state), do: state

  # `Juggernaut.Plan.Git.diff/4` pins the `b/` prefix, so a name without it (`/dev/null`
  # for a deleted file) is no file. git quotes a name holding a quote, a backslash, a
  # control character or (with core.quotePath) a non-ASCII byte, and ends a name holding a
  # space with a tab.
  defp name("\"" <> quoted), do: unquote_c(quoted, <<>>)
  defp name(name), do: String.trim_trailing(name, "\t")

  defp file("b/" <> path, acc), do: {false, path, Map.put_new(acc, path, MapSet.new())}
  defp file(_name, acc), do: {false, nil, acc}

  # C escapes and octal bytes, up to the closing quote.
  defp unquote_c(<<"\"", _rest::binary>>, acc), do: acc

  defp unquote_c(<<"\\", a, b, c, rest::binary>>, acc)
       when a in ?0..?3 and b in ?0..?7 and c in ?0..?7,
       do: unquote_c(rest, <<acc::binary, String.to_integer(<<a, b, c>>, 8)>>)

  defp unquote_c(<<"\\", char, rest::binary>>, acc),
    do: unquote_c(rest, <<acc::binary, Map.get(@escapes, char, char)>>)

  defp unquote_c(<<char, rest::binary>>, acc), do: unquote_c(rest, <<acc::binary, char>>)
  defp unquote_c(<<>>, acc), do: acc

  # `-a,b +c,d @@ context`: the lines of the new side `c,d`.
  defp hunk_lines(header) do
    case String.split(header, " ", parts: 3) do
      [_old, "+" <> new, "@@" <> _context] -> new |> String.split(",") |> new_lines()
      _malformed -> []
    end
  end

  defp new_lines([start]), do: new_lines([start, "1"])

  defp new_lines([start, count]) do
    case {Integer.parse(start), Integer.parse(count)} do
      {{start, ""}, {count, ""}} -> lines(start, count)
      _not_digits -> []
    end
  end

  defp new_lines(_parts), do: []

  defp lines(start, 0), do: [start, start + 1]
  defp lines(start, count), do: Enum.to_list(start..(start + count - 1))

  defp add(acc, file, lines), do: Map.update!(acc, file, &MapSet.union(&1, MapSet.new(lines)))

  @doc "Whether any of `changed` lies in `range`."
  @spec touched?(Range.t(), MapSet.t(pos_integer())) :: boolean()
  def touched?(range, changed), do: Enum.any?(changed, &(&1 in range))
end
