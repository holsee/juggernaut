defmodule Juggernaut.Plan.Hunks do
  @moduledoc """
  Changed lines from `git diff -U0` output, and which function clauses they touch
  (`DESIGN.md` §3 `--since`, plan I11).

  Only the new side of each hunk counts: `@@ -a,b +c,d @@` changes lines `c..c+d-1` of
  the new file. A hunk that only deletes (`d = 0`) touches the lines on both sides of
  the deletion (`c` and `c + 1`), so removing code inside a clause selects that clause.
  A deleted file (`+++ /dev/null`) has no lines.
  """

  @type t :: %{String.t() => MapSet.t(pos_integer())}

  @doc "Changed lines per file (paths as git prints them after `b/`)."
  @spec parse(String.t()) :: t()
  def parse(diff) do
    diff
    |> String.split("\n")
    |> Enum.reduce({nil, %{}}, &line/2)
    |> elem(1)
  end

  defp line("+++ /dev/null" <> _rest, {_file, acc}), do: {nil, acc}
  defp line("+++ b/" <> path, {_file, acc}), do: {path, Map.put_new(acc, path, MapSet.new())}

  defp line("@@ " <> _rest = header, {file, acc}) when is_binary(file) do
    case Regex.run(~r/\A@@ -\d+(?:,\d+)? \+(\d+)(?:,(\d+))? @@/, header) do
      [_all, start] ->
        {file, add(acc, file, lines(String.to_integer(start), 1))}

      [_all, start, count] ->
        {file, add(acc, file, lines(String.to_integer(start), String.to_integer(count)))}

      nil ->
        {file, acc}
    end
  end

  defp line(_other, state), do: state

  defp lines(start, 0), do: [start, start + 1]
  defp lines(start, count), do: Enum.to_list(start..(start + count - 1))

  defp add(acc, file, lines), do: Map.update!(acc, file, &MapSet.union(&1, MapSet.new(lines)))

  @doc "Whether any of `changed` lies in `range`."
  @spec touched?(Range.t(), MapSet.t(pos_integer())) :: boolean()
  def touched?(range, changed), do: Enum.any?(changed, &(&1 in range))
end
