defmodule Juggernaut.Operators.Regex do
  @moduledoc """
  Mutates a non-interpolated `~r` sigil (Mutare `regex`, a reduced set). Each change is
  its own mutant, labelled with Mutare's variants:

    * `pattern` - the whole pattern → `~r//` and `~r/juggernaut/`;
    * `anchor` - a leading `^` or `\\A`, or a trailing `$`, `\\z` or `\\Z`, removed;
    * `class` - `\\d`, `\\w`, `\\s`, `\\b` swapped with their complements, a class's
      negation toggled;
    * `dot` - `.`↔`\\.` outside classes;
    * `quantifier` - `+`↔`*`, `+`, `*` or `?` removed, `?` → `+` and `*`;
    * `laziness` - a lazy suffix added to a greedy `+`, `*` or `?`;
    * `alternation` - one top-level branch removed;
    * `modifier` - each sigil modifier removed.

  Every candidate must compile with `Regex.compile/2`. Not made (Mutare makes them):
  anchor exchanges, range endpoint moves, scoped dotall variants and bound changes.
  """

  use Juggernaut.Operator,
    name: :regex,
    variants: ~w(pattern anchor class dot quantifier laziness alternation modifier)

  alias Juggernaut.Operators.Helpers

  @complements %{
    "\\d" => "\\D",
    "\\D" => "\\d",
    "\\w" => "\\W",
    "\\W" => "\\w",
    "\\s" => "\\S",
    "\\S" => "\\s",
    "\\b" => "\\B",
    "\\B" => "\\b"
  }

  @impl Juggernaut.Operator
  def mutate({:sigil_r, _meta, _args} = node, _ctx) do
    case Helpers.sigil_content(node) do
      {:ok, _name, source, modifiers} -> mutants(source, modifiers)
      :error -> []
    end
  end

  def mutate(_node, _ctx), do: []

  defp mutants(source, modifiers) do
    tokens = tokens(source)

    candidates =
      [{"pattern", "", modifiers}, {"pattern", Helpers.sentinel(), modifiers}] ++
        Enum.map(edits(tokens), fn {variant, edited} -> {variant, edited, modifiers} end) ++
        modifier_drops(source, modifiers)

    candidates
    |> Enum.reject(fn {_variant, new, mods} -> new == source and mods == modifiers end)
    |> Enum.filter(fn {_variant, new, mods} -> compiles?(new, mods) end)
    |> Enum.uniq_by(fn {_variant, new, mods} -> {new, mods} end)
    |> Enum.map(fn {variant, new, mods} -> {variant, Helpers.sigil(:sigil_r, new, mods)} end)
  end

  defp modifier_drops(source, modifiers) do
    for char <- Enum.uniq(modifiers), do: {"modifier", source, List.delete(modifiers, char)}
  end

  defp compiles?(source, modifiers) do
    match?({:ok, _regex}, Regex.compile(source, List.to_string(modifiers)))
  end

  # Edits -------------------------------------------------------------------------------

  defp edits(tokens) do
    indexed = Enum.with_index(tokens)
    last = length(tokens) - 1

    Enum.flat_map(indexed, fn {token, i} -> token_edits(token, i, last, tokens) end) ++
      alternation(tokens)
  end

  defp token_edits({:anchor, text}, i, last, tokens) do
    if anchored?(text, i, last), do: [{"anchor", replace(tokens, i, "")}], else: []
  end

  defp token_edits({:escape, text}, i, _last, tokens), do: escape_edits(text, i, tokens)

  defp token_edits({:class, text}, i, _last, tokens),
    do: [{"class", replace(tokens, i, toggle(text))}]

  defp token_edits({:dot, _text}, i, _last, tokens), do: [{"dot", replace(tokens, i, "\\.")}]

  defp token_edits({:quantifier, text}, i, _last, tokens) do
    suffixed? = match?({:suffix, _text}, Enum.at(tokens, i + 1))
    quantifier_edits(text, i, tokens) ++ laziness(text, i, tokens, suffixed?)
  end

  defp token_edits(_token, _i, _last, _tokens), do: []

  # A leading `^`/`\A` or a trailing `$`/`\z`/`\Z`.
  defp anchored?(text, 0, _last) when text in ["^", "\\A"], do: true
  defp anchored?(text, last, last) when text in ["$", "\\z", "\\Z"], do: true
  defp anchored?(_text, _i, _last), do: false

  defp escape_edits("\\.", i, tokens), do: [{"dot", replace(tokens, i, ".")}]

  defp escape_edits(text, i, tokens) do
    case Map.fetch(@complements, text) do
      {:ok, new} -> [{"class", replace(tokens, i, new)}]
      :error -> []
    end
  end

  defp toggle("[^" <> rest), do: "[" <> rest
  defp toggle("[" <> rest), do: "[^" <> rest

  defp quantifier_edits("+", i, tokens),
    do: [{"quantifier", replace(tokens, i, "*")}, {"quantifier", replace(tokens, i, "")}]

  defp quantifier_edits("*", i, tokens),
    do: [{"quantifier", replace(tokens, i, "+")}, {"quantifier", replace(tokens, i, "")}]

  defp quantifier_edits("?", i, tokens) do
    for new <- ["", "+", "*"], do: {"quantifier", replace(tokens, i, new)}
  end

  defp laziness(_text, _i, _tokens, true), do: []
  defp laziness(text, i, tokens, false), do: [{"laziness", replace(tokens, i, text <> "?")}]

  defp alternation(tokens) do
    branches = split_top(tokens, [], [], 0)

    if length(branches) > 1 do
      for i <- 0..(length(branches) - 1) do
        {"alternation", branches |> List.delete_at(i) |> Enum.map_join("|", &join/1)}
      end
    else
      []
    end
  end

  defp split_top([], current, acc, _depth), do: Enum.reverse([Enum.reverse(current) | acc])

  defp split_top([{:alternation, _text} | rest], current, acc, 0),
    do: split_top(rest, [], [Enum.reverse(current) | acc], 0)

  defp split_top([{:open, _text} = token | rest], current, acc, depth),
    do: split_top(rest, [token | current], acc, depth + 1)

  defp split_top([{:close, _text} = token | rest], current, acc, depth),
    do: split_top(rest, [token | current], acc, depth - 1)

  defp split_top([token | rest], current, acc, depth),
    do: split_top(rest, [token | current], acc, depth)

  defp replace(tokens, i, text), do: tokens |> List.replace_at(i, {:char, text}) |> join()

  defp join(tokens), do: Enum.map_join(tokens, fn {_type, text} -> text end)

  # Tokens ------------------------------------------------------------------------------

  @doc false
  @spec tokens(String.t()) :: [{atom(), String.t()}]
  def tokens(source), do: source |> String.graphemes() |> scan([])

  defp scan([], acc), do: Enum.reverse(acc)

  defp scan(["\\", char | rest], acc) do
    type = if char in ["A", "z", "Z"], do: :anchor, else: :escape
    scan(rest, [{type, "\\" <> char} | acc])
  end

  defp scan(["[" | rest], acc) do
    {class, rest} = class(rest, ["["], true)
    scan(rest, [{:class, class} | acc])
  end

  defp scan([char | rest], acc), do: scan(rest, [{type(char, acc), char} | acc])

  defp type(char, _acc) when char in ["^", "$"], do: :anchor
  defp type(".", _acc), do: :dot
  defp type("|", _acc), do: :alternation
  defp type("(", _acc), do: :open
  defp type(")", _acc), do: :close
  defp type(char, [{:quantifier, _text} | _acc]) when char in ["?", "+"], do: :suffix

  defp type(char, [{previous, _text} | _acc]) when char in ["+", "*", "?"] and previous != :open,
    do: :quantifier

  defp type(_char, _acc), do: :char

  # A class ends at the first unescaped `]` that is not its first character.
  defp class([], acc, _first?), do: {Enum.join(Enum.reverse(acc)), []}
  defp class(["\\", char | rest], acc, _first?), do: class(rest, [char, "\\" | acc], false)
  defp class(["^" | rest], ["["] = acc, true), do: class(rest, ["^" | acc], true)
  defp class(["]" | rest], acc, false), do: {Enum.join(Enum.reverse(["]" | acc])), rest}
  defp class([char | rest], acc, _first?), do: class(rest, [char | acc], false)
end
