defmodule Juggernaut.Plan.Glob do
  @moduledoc """
  Path globs as `Path.wildcard/2` reads them, matched against a relative path without
  touching the file system: `**` matches any number of directories, `*` and `?` stay
  within one path segment, `{a,b}` is an alternation and `[ab]`, `[a,b]` or `[a-z]` match
  one listed character (a comma is listed too, a `-` at either end is literal, nothing
  negates). A glob without wildcards matches the path itself and anything under it when
  it names a directory (`lib/core`).
  """

  @doc "Whether `path` (relative, `/`-separated) matches `glob`."
  @spec match?(String.t(), String.t()) :: boolean()
  def match?(glob, path) do
    glob = String.trim_trailing(glob, "/")

    Regex.match?(regex(glob), path) or
      (not wildcard?(glob) and String.starts_with?(path, glob <> "/"))
  end

  defp wildcard?(glob), do: String.contains?(glob, ["*", "?", "{", "["])

  defp regex(glob) do
    body = glob |> String.graphemes() |> translate(0, []) |> IO.iodata_to_binary()
    Regex.compile!("\\A" <> body <> "\\z", "u")
  end

  defp translate([], _depth, acc), do: Enum.reverse(acc)
  defp translate(["*", "*", "/" | rest], d, acc), do: translate(rest, d, ["(?:.*/)?" | acc])
  defp translate(["*", "*" | rest], d, acc), do: translate(rest, d, [".*" | acc])
  defp translate(["*" | rest], d, acc), do: translate(rest, d, ["[^/]*" | acc])
  defp translate(["?" | rest], d, acc), do: translate(rest, d, ["[^/]" | acc])
  defp translate(["{" | rest], d, acc), do: translate(rest, d + 1, ["(?:" | acc])
  defp translate(["}" | rest], d, acc) when d > 0, do: translate(rest, d - 1, [")" | acc])
  defp translate(["," | rest], d, acc) when d > 0, do: translate(rest, d, ["|" | acc])

  defp translate(["[" | rest], d, acc) do
    {class, rest} = bracket(rest)
    translate(rest, d, [class | acc])
  end

  defp translate([char | rest], d, acc), do: translate(rest, d, [Regex.escape(char) | acc])

  # A closed, non-empty `[...]` is a class; an unclosed or empty one is a literal `[`.
  defp bracket(rest) do
    case Enum.split_while(rest, &(&1 != "]")) do
      {[_ | _] = members, ["]" | after_class]} -> {["[", class(members), "]"], after_class}
      _unclosed -> {Regex.escape("["), rest}
    end
  end

  # Every member as a code point escape, so no character means anything in the class.
  # A range runs low to high; a reversed one (`[z-a]`) is three listed characters, as
  # `:filelib` reads it.
  defp class([from, "-", to | rest]) when from <= to,
    do: [escape(from), "-", escape(to) | class(rest)]

  defp class([char | rest]), do: [escape(char) | class(rest)]
  defp class([]), do: []

  defp escape(char),
    do: char |> String.to_charlist() |> Enum.map(&"\\x{#{Integer.to_string(&1, 16)}}")
end
