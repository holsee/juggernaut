defmodule Juggernaut.Sandbox.MixExs do
  @moduledoc """
  The sandbox's copy of `mix.exs` (design notes §10.2): the project's file with every
  relative `path:` given as a string literal (path dependencies such as
  `{:juggernaut, path: "../.."}`) made absolute against the project root, because the
  sandbox lives at another depth. Everything else is copied as written; a path computed
  at run time is left alone.
  """

  alias Juggernaut.Schemata.Text

  @doc "`source` (a `mix.exs`) with relative literal `path:` values expanded against `root`."
  @spec rewrite(String.t(), Path.t()) :: String.t()
  def rewrite(source, root) do
    case Sourceror.parse_string(source) do
      {:ok, ast} ->
        text = Text.new(source)

        edits =
          ast
          |> Macro.prewalk([], &collect/2)
          |> elem(1)
          |> Enum.flat_map(&edit(&1, text, root))

        text |> Text.render_all(edits) |> Text.to_binary()

      {:error, _reason} ->
        source
    end
  end

  defp collect({{:__block__, _m, [:path]}, {:__block__, _meta, [path]} = value} = node, acc)
       when is_binary(path),
       do: {node, [{path, value} | acc]}

  defp collect(node, acc), do: {node, acc}

  defp edit({path, value}, text, root) do
    with :relative <- Path.type(path),
         %{start: start, end: stop} <- Sourceror.get_range(value),
         {:ok, {from, to}} <-
           Text.range_offsets(text, %{
             start: {start[:line], start[:column]},
             end: {stop[:line], stop[:column]}
           }) do
      [{:replace, from, to, [{inspect(Path.expand(path, root)), nil}]}]
    else
      _other -> []
    end
  end
end
