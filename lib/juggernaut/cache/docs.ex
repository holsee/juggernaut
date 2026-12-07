defmodule Juggernaut.Cache.Docs do
  @moduledoc """
  The documents a source names (design notes §7.3, HOL-140): under the default
  `cache_inputs: :tracked` the documentation (the Markdown files at the root, `docs/**`
  and `.github/**`) is no cache input, but a test or the code that reads one at run time
  (`File.read!("STANDARDS.md")`) or while it compiles names it as a string. Such a
  document is an input of the cached results that rest on the file that names it (review
  C-4): a commit that changes `STANDARDS.md` drops the results of the tests that read it,
  not the whole cache, and a test that names the changelog only for a fixture in a
  temporary directory costs the cache its own results, not every one, when the
  project's changelog changes.

  A document is named by a string that is its path, or a path ending in it:
  `"STANDARDS.md"`, `"../docs/guide.md"`. A mention in a comment or a doc
  (`see README.md`) does not count, nor does a path built from parts
  (`Path.join("docs", "a.md")`).
  """

  @doc """
  Whether `file` (relative to the project) is documentation, which `:tracked` leaves out:
  a Markdown file at the root, or a file under `docs/` or `.github/`.
  """
  @spec doc?(String.t()) :: boolean()
  def doc?(file),
    do:
      (Path.extname(file) == ".md" and not String.contains?(file, "/")) or
        Enum.any?(["docs", ".github"], &(file == &1 or String.starts_with?(file, &1 <> "/")))

  @doc """
  The documents of `docs` each of `sources` names (`source => documents`, both relative to
  `root`), leaving out the sources that name none; a source that cannot be read names
  none.
  """
  @spec by_source(Path.t(), [String.t()], [String.t()]) :: %{String.t() => [String.t()]}
  def by_source(_root, [], _sources), do: %{}

  def by_source(root, docs, sources) do
    pattern = :binary.compile_pattern(Enum.flat_map(docs, &[~s("#{&1}"), ~s(/#{&1}")]))

    # juggernaut:ignore[call_removal] a source given twice is read twice, to the same names
    for source <- Enum.uniq(sources),
        {:ok, text} <- [File.read(Path.join(root, source))],
        named = text |> names(pattern) |> Enum.uniq() |> Enum.sort(),
        named != [],
        into: %{},
        do: {source, named}
  end

  @doc "The documents of `docs` that any of `sources` names, sorted (`by_source/3`)."
  @spec named(Path.t(), [String.t()], [String.t()]) :: [String.t()]
  def named(root, docs, sources),
    do:
      root
      |> by_source(docs, sources)
      |> Map.values()
      |> Enum.concat()
      |> Enum.uniq()
      |> Enum.sort()

  # Each match less the quote or slash before the path and the quote after it.
  defp names(text, pattern),
    do:
      for(
        {at, length} <- :binary.matches(text, pattern),
        do: binary_part(text, at + 1, length - 2)
      )
end
