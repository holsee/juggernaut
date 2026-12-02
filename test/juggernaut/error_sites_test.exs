defmodule Juggernaut.ErrorSitesTest do
  @moduledoc """
  Every place in `lib/` that builds an infrastructure error (exit 3) names its category
  and whether a retry can help, so no exit-3 path falls back to `internal` unseen: the
  function that calls `Error.infrastructure/2` holds a map literal with `category:` and
  `retry:` keys.
  """
  use Juggernaut.UnitCase, async: true

  # Reads the project's own sources: in a mutation worker those are metamutants.
  @moduletag :source_corpus

  @root Path.expand("../..", __DIR__)

  defp sites do
    for file <- Path.wildcard(Path.join(@root, "lib/**/*.ex")),
        {:ok, ast} = file |> File.read!() |> Code.string_to_quoted(columns: true),
        {name, body} <- functions(ast),
        call?(body) do
      {Path.relative_to(file, @root), name, categorised?(body)}
    end
  end

  defp functions(ast) do
    {_ast, found} =
      Macro.prewalk(ast, [], fn
        {kind, _meta, [head, body]} = node, acc when kind in [:def, :defp] ->
          {node, [{name(head), body} | acc]}

        node, acc ->
          {node, acc}
      end)

    found
  end

  defp name({:when, _meta, [head | _guards]}), do: name(head)
  defp name({name, meta, args}) when is_list(args), do: "#{name}/#{length(args)}:#{meta[:line]}"
  defp name({name, meta, _context}), do: "#{name}/0:#{meta[:line]}"

  defp call?(body) do
    found?(body, fn
      {{:., _, [{:__aliases__, _, alias}, :infrastructure]}, _, [_message, _details]} ->
        List.last(alias) == :Error

      {{:., _, [{:__aliases__, _, alias}, :infrastructure]}, _, [_message]} ->
        List.last(alias) == :Error

      _node ->
        false
    end)
  end

  defp categorised?(body) do
    found?(body, fn
      {:%{}, _meta, pairs} when is_list(pairs) ->
        keys = for {key, _value} <- pairs, do: key
        :category in keys and :retry in keys

      _node ->
        false
    end)
  end

  defp found?(ast, match?) do
    {_ast, found} = Macro.prewalk(ast, false, fn node, acc -> {node, acc or match?.(node)} end)
    found
  end

  test "every infrastructure error in lib/ names its category and retry" do
    found = sites()
    assert length(found) >= 25
    assert for({file, name, false} <- found, do: "#{file} #{name}") == []
  end
end
