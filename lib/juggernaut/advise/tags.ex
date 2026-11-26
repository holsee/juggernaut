defmodule Juggernaut.Advise.Tags do
  @moduledoc """
  The tags each test file declares, read from its source without running it, for
  `mix juggernaut.advise` (`Juggernaut.Advise`): `@moduletag`, `@describetag` and `@tag`
  values (an atom, a list of atoms, or `key: value` with a truthy value), plus the tags of
  each case template the file `use`s that is defined under the test paths (a
  `Juggernaut.IntegrationCase` whose `using` block sets `@moduletag :fixture`, say).

  Read statically, so a tag computed at run time is not seen; a file that does not parse
  has no tags.
  """

  @tag_attributes [:moduletag, :describetag, :tag]

  @doc """
  The tags of each of `test_files` (relative to `root`), with the case templates defined
  in the other `.ex`/`.exs` files under `test_paths`.
  """
  @spec of_files(Path.t(), [String.t()], [String.t()]) :: %{String.t() => [atom()]}
  def of_files(root, test_files, test_paths) do
    templates = templates(root, test_paths, MapSet.new(test_files))
    Map.new(test_files, &{&1, file_tags(Path.join(root, &1), templates)})
  end

  defp templates(root, test_paths, test_files) do
    for path <- test_paths,
        file <- Path.wildcard(Path.join([root, path, "**", "*.{ex,exs}"])),
        Path.relative_to(file, root) not in test_files,
        {:ok, ast} <- [parse(file)],
        {module, body} <- modules(ast),
        into: %{},
        do: {module, tags(body)}
  end

  defp file_tags(file, templates) do
    case parse(file) do
      {:ok, ast} ->
        used = for module <- uses(ast), tag <- Map.get(templates, module, []), do: tag
        (tags(ast) ++ used) |> Enum.uniq() |> Enum.sort()

      :error ->
        []
    end
  end

  defp parse(file) do
    with {:ok, source} <- File.read(file),
         {:ok, ast} <- Code.string_to_quoted(source, emit_warnings: false) do
      {:ok, ast}
    else
      _unreadable -> :error
    end
  end

  @doc "The tags `ast` sets with `@moduletag`, `@describetag` or `@tag`."
  @spec tags(Macro.t()) :: [atom()]
  def tags(ast) do
    {_ast, found} =
      Macro.prewalk(ast, [], fn
        {:@, _, [{attribute, _, [value]}]} = node, acc when attribute in @tag_attributes ->
          {node, values(value) ++ acc}

        node, acc ->
          {node, acc}
      end)

    found |> Enum.uniq() |> Enum.sort()
  end

  defp values(atom) when is_atom(atom) and atom not in [nil, true, false], do: [atom]
  defp values(list) when is_list(list), do: Enum.flat_map(list, &values/1)
  defp values({key, value}) when is_atom(key) and value not in [nil, false], do: [key]
  defp values(_other), do: []

  # The modules a file `use`s, as names.
  defp uses(ast) do
    {_ast, found} =
      Macro.prewalk(ast, [], fn
        {:use, _, [{:__aliases__, _, parts} | _]} = node, acc -> {node, [name(parts) | acc]}
        node, acc -> {node, acc}
      end)

    found
  end

  defp modules(ast) do
    {_ast, found} =
      Macro.prewalk(ast, [], fn
        {:defmodule, _, [{:__aliases__, _, parts}, [do: body]]} = node, acc ->
          {node, [{name(parts), body} | acc]}

        node, acc ->
          {node, acc}
      end)

    found
  end

  defp name(parts), do: Enum.map_join(parts, ".", &to_string/1)
end
