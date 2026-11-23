defmodule Juggernaut.Plan.Glob do
  @moduledoc """
  Path globs as `Path.wildcard/2` reads them, matched against a relative path without
  touching the file system: `**` matches any number of directories, `*` and `?` stay
  within one path segment, `{a,b}` is an alternation. A glob without wildcards matches
  the path itself and anything under it when it names a directory (`lib/core`).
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
    Regex.compile!("\\A" <> body <> "\\z")
  end

  defp translate([], _depth, acc), do: Enum.reverse(acc)
  defp translate(["*", "*", "/" | rest], d, acc), do: translate(rest, d, ["(?:.*/)?" | acc])
  defp translate(["*", "*" | rest], d, acc), do: translate(rest, d, [".*" | acc])
  defp translate(["*" | rest], d, acc), do: translate(rest, d, ["[^/]*" | acc])
  defp translate(["?" | rest], d, acc), do: translate(rest, d, ["[^/]" | acc])
  defp translate(["{" | rest], d, acc), do: translate(rest, d + 1, ["(?:" | acc])
  defp translate(["}" | rest], d, acc) when d > 0, do: translate(rest, d - 1, [")" | acc])
  defp translate(["," | rest], d, acc) when d > 0, do: translate(rest, d, ["|" | acc])
  defp translate([char | rest], d, acc), do: translate(rest, d, [Regex.escape(char) | acc])
end
