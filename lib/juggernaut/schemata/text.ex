defmodule Juggernaut.Schemata.Text do
  @moduledoc """
  Source text addressed by byte offset, and the edit tree a metamutant is rendered from
  (design notes §10.3, §10.4).

  Positions in mutants are `{line, column}`, 1-based, columns counted in characters
  (graphemes): an emoji of several codepoints is one column (HOL-601). `offset/2` turns one
  into a byte offset. The columns of parsed code are mostly the same, but not on every
  line, so `node_offsets/2` and `token_offset/3` place a node and a token of it
  (`Juggernaut.Columns`).

  An edit covers the bytes `from..to` (end exclusive) of the source:

    * `{:wrap, from, to, prefix, suffix, owner}`: the original bytes, with the edits
      inside them applied, between two lists of chunks;
    * `{:replace, from, to, chunks}`: the chunks instead of the bytes; edits inside are
      dropped;
    * `{:region, from, to, owner}`: the bytes with the edits inside applied, owned by
      `owner`.

  Edits must nest or be disjoint. Rendering gives chunks, `{text, owner}`, where the
  owner says which switches a piece of output belongs to: `nil` (code as written),
  `{:group, switches}` (code a site or a lifted function wraps) or `{:branch,
  switches}` (one mutant's code). `spans/1` places the chunks in the output by line and
  column, and `blame/2` names the switches responsible for a compile diagnostic there.
  """

  alias Juggernaut.Columns

  @enforce_keys [:source, :lines, :starts]
  defstruct [:source, :lines, :starts]

  @type t :: %__MODULE__{source: binary(), lines: tuple(), starts: tuple()}
  @type position :: {pos_integer(), pos_integer()}
  @type owner :: nil | {:group | :branch, [pos_integer()]}
  @type chunk :: {iodata(), owner()}
  @type edit ::
          {:wrap, non_neg_integer(), non_neg_integer(), [chunk()], [chunk()], owner()}
          | {:replace, non_neg_integer(), non_neg_integer(), [chunk()]}
          | {:region, non_neg_integer(), non_neg_integer(), owner()}
  @type span :: %{start: position(), stop: position(), owner: owner()}

  @doc "Indexes `source` by line."
  @spec new(binary()) :: t()
  def new(source) do
    lines = String.split(source, "\n")

    starts =
      lines
      |> Enum.map_reduce(0, fn line, at -> {at, at + byte_size(line) + 1} end)
      |> elem(0)

    %__MODULE__{source: source, lines: List.to_tuple(lines), starts: List.to_tuple(starts)}
  end

  @doc "The byte offset of `{line, column}`, or `:error` outside the text."
  @spec offset(t(), position()) :: {:ok, non_neg_integer()} | :error
  def offset(%__MODULE__{lines: lines, starts: starts}, {line, column})
      when line >= 1 and line <= tuple_size(lines) and column >= 1 do
    text = elem(lines, line - 1)
    prefix = text |> String.graphemes() |> Enum.take(column - 1)

    # A column one past the line's last character (an exclusive end) is allowed.
    if length(prefix) == column - 1,
      do: {:ok, elem(starts, line - 1) + IO.iodata_length(prefix)},
      else: :error
  end

  def offset(_text, _position), do: :error

  @doc "The bytes `from..to` (end exclusive)."
  @spec slice(t(), non_neg_integer(), non_neg_integer()) :: binary()
  def slice(%__MODULE__{source: source}, from, to), do: binary_part(source, from, to - from)

  @doc "The bytes of `range` (a mutant location), or `:error`."
  @spec range_offsets(t(), %{start: position(), end: position()}) ::
          {:ok, {non_neg_integer(), non_neg_integer()}} | :error
  def range_offsets(text, %{start: start, end: stop}) do
    with {:ok, from} <- offset(text, start),
         {:ok, to} <- offset(text, stop),
         true <- from <= to do
      {:ok, {from, to}}
    else
      _other -> :error
    end
  end

  @doc "The bytes of `node`, parsed from the text, or `:error`."
  @spec node_offsets(t(), Macro.t()) ::
          {:ok, {non_neg_integer(), non_neg_integer()}} | :error
  def node_offsets(%__MODULE__{lines: lines} = text, node) do
    case Columns.range(node, Tuple.to_list(lines), fn _lines -> parsed(node) end) do
      {:ok, range} -> range_offsets(text, range)
      _unclear_or_unranged -> :error
    end
  end

  defp parsed(node) do
    case Sourceror.get_range(node) do
      %{start: start, end: stop} ->
        {:ok, %{start: {start[:line], start[:column]}, end: {stop[:line], stop[:column]}}}

      nil ->
        :error
    end
  end

  @doc "The byte offset of `token`, which the parser puts at `meta`'s line and column."
  @spec token_offset(t(), keyword(), String.t()) :: {:ok, non_neg_integer()} | :error
  def token_offset(%__MODULE__{lines: lines} = text, meta, token) do
    with line when is_integer(line) <- meta[:line],
         column when is_integer(column) <- meta[:column],
         {:ok, position} <- Columns.token(Tuple.to_list(lines), {line, column}, token) do
      offset(text, position)
    else
      _unclear_or_unplaced -> :error
    end
  end

  # Rendering ----------------------------------------------------------------------------

  @doc """
  Renders `from..to` of `text` with `edits` (which must lie inside it) applied; gaps
  belong to `owner`.
  """
  @spec render(t(), [edit()], non_neg_integer(), non_neg_integer(), owner()) :: [chunk()]
  def render(text, edits, from, to, owner \\ nil) do
    edits
    |> Enum.sort_by(&{bounds(&1), order(&1)}, &sorter/2)
    |> nest()
    |> render_range(text, from, to, owner)
  end

  @doc "Renders the whole text with `edits` applied."
  @spec render_all(t(), [edit()]) :: [chunk()]
  def render_all(%__MODULE__{source: source} = text, edits),
    do: render(text, edits, 0, byte_size(source))

  @doc "The output text of `chunks`."
  @spec to_binary([chunk()]) :: binary()
  def to_binary(chunks), do: chunks |> Enum.map(&elem(&1, 0)) |> IO.iodata_to_binary()

  # Outer edits first: by start, then the longer one, then a region before what it holds.
  defp sorter({{from_a, to_a}, order_a}, {{from_b, to_b}, order_b}),
    do: {from_a, -to_a, order_a} <= {from_b, -to_b, order_b}

  defp bounds({:wrap, from, to, _prefix, _suffix, _owner}), do: {from, to}
  defp bounds({:replace, from, to, _chunks}), do: {from, to}
  defp bounds({:region, from, to, _owner}), do: {from, to}

  defp order({:region, _from, _to, _owner}), do: 0
  defp order(_edit), do: 1

  defp nest([]), do: []

  defp nest([edit | rest]) do
    {_from, to} = bounds(edit)
    {inside, outside} = Enum.split_while(rest, &inside?(&1, to))
    [{edit, nest(inside)} | nest(outside)]
  end

  defp inside?(edit, outer_to) do
    {from, to} = bounds(edit)

    cond do
      from >= outer_to -> false
      to <= outer_to -> true
      true -> raise ArgumentError, "edits overlap at bytes #{from}..#{to}"
    end
  end

  defp render_range(nodes, text, from, to, owner) do
    {chunks, at} =
      Enum.reduce(nodes, {[], from}, fn {edit, children}, {acc, at} ->
        {edit_from, edit_to} = bounds(edit)
        gap = gap(text, at, edit_from, owner)
        {[render_edit(edit, children, text) | [gap | acc]], edit_to}
      end)

    [gap(text, at, to, owner) | chunks] |> Enum.reverse() |> List.flatten()
  end

  defp gap(_text, at, at, _owner), do: []
  defp gap(text, from, to, owner), do: [{slice(text, from, to), owner}]

  defp render_edit({:wrap, from, to, prefix, suffix, owner}, children, text),
    do: prefix ++ render_range(children, text, from, to, owner) ++ suffix

  defp render_edit({:replace, _from, _to, chunks}, _children, _text), do: chunks

  defp render_edit({:region, from, to, owner}, children, text),
    do: render_range(children, text, from, to, owner)

  # Spans and blame ----------------------------------------------------------------------

  @doc "Where each owned chunk lands in the output: start and end `{line, column}`."
  @spec spans([chunk()]) :: [span()]
  def spans(chunks) do
    chunks
    |> Enum.map_reduce({1, 1}, fn {iodata, owner}, start ->
      stop = advance(start, IO.iodata_to_binary(iodata))
      {%{start: start, stop: stop, owner: owner}, stop}
    end)
    |> elem(0)
    |> Enum.reject(&is_nil(&1.owner))
  end

  defp advance({line, column}, binary) do
    case String.split(binary, "\n") do
      [one] -> {line, column + String.length(one)}
      parts -> {line + length(parts) - 1, String.length(List.last(parts)) + 1}
    end
  end

  @doc """
  The switches a diagnostic at `position` (`{line, column}` or a line) blames: the owner
  of the chunk there, or for a bare line every branch on it (else every group). Empty
  when the position is in code as written.
  """
  @spec blame([span()], position() | pos_integer()) :: [pos_integer()]
  def blame(spans, {line, column}) do
    case owner_at(spans, {line, column}) do
      {_kind, switches} -> switches
      nil -> blame(spans, line)
    end
  end

  def blame(spans, line) when is_integer(line) do
    on_line = Enum.filter(spans, &on_line?(&1, line))

    case owned(on_line, :branch) do
      [] -> owned(on_line, :group)
      branches -> branches
    end
  end

  defp on_line?(%{start: {first, _c1}, stop: {last, _c2}}, line),
    do: first <= line and line <= last

  @doc "The owner of the chunk at `{line, column}`, or `nil` (code as written, or a bare line)."
  @spec owner_at([span()], position() | pos_integer()) :: owner()
  def owner_at(spans, {_line, _column} = position) do
    case Enum.find(spans, &(&1.start <= position and position < &1.stop)) do
      %{owner: owner} -> owner
      nil -> nil
    end
  end

  def owner_at(_spans, _line), do: nil

  defp owned(spans, kind) do
    spans
    |> Enum.flat_map(fn %{owner: {owner_kind, switches}} ->
      if owner_kind == kind, do: switches, else: []
    end)
    |> Enum.uniq()
    |> Enum.sort()
  end
end
