defmodule Juggernaut.Ignore do
  @moduledoc """
  Ignore comments (`DESIGN.md` §8.3): Mutare's grammar under each configured prefix
  (default `juggernaut:ignore` and `mutare:ignore`).

    * `# <prefix>` covers one line: its own line when it follows code, else the next code
      line, reading through comment lines (a blank line ends the search, and the directive
      then covers nothing);
    * `# <prefix>-start` ... `# <prefix>-end` cover every line between them, both
      included; regions do not nest;
    * `# <prefix>-file` covers the whole file.

  After the verb, an optional `[family, family:label, ...]` filter, then the reason. A
  directive matches a mutant when it covers the mutant's first line and the filter is
  absent or names its family (and, with a label, its variant, case-insensitively). When
  several match, the most specific filter wins (label, then family, then none), then the
  narrowest scope (line, region, file), then the earliest comment.

  Errors (exit 2): an unpaired or nested region marker, an end marker of
  another prefix than the open start, an unknown label for a known
  family, and a `juggernaut:ignore` directive without a reason (Juggernaut's own prefix
  requires one; `mutare:ignore` keeps Mutare's rule). Warnings: a directive that ignores
  nothing, an unknown family, a malformed or empty filter, and a comment that claims a
  prefix's namespace with an unknown verb (`# mutare:ingore`). Under `strict_ignores`
  warnings are errors too.
  """

  alias Juggernaut.Ignore.Directive
  alias Juggernaut.Operators.Catalog
  alias Juggernaut.Operators.Registry

  @reason_required "juggernaut:ignore"

  @type issue :: %{code: atom(), message: String.t(), line: pos_integer()}
  @type comment :: %{line: pos_integer(), column: pos_integer(), text: String.t()}
  @type parsed :: %{directives: [Directive.t()], errors: [issue()], warnings: [issue()]}

  @doc "Parses the directives among `comments` of a file whose lines are `lines`."
  @spec parse([String.t()], [comment()], [String.t()]) :: parsed()
  def parse(lines, comments, prefixes) do
    kinds = line_kinds(lines)

    comments
    |> Enum.sort_by(& &1.line)
    |> Enum.reduce(%{tokens: [], errors: [], warnings: []}, &read(&1, &2, prefixes))
    |> then(fn acc -> pair(Enum.reverse(acc.tokens), kinds, acc) end)
  end

  defp read(comment, acc, prefixes) do
    case Enum.find_value(prefixes, &directive(comment.text, &1)) do
      {prefix, scope, rest} ->
        token = %{prefix: prefix, scope: scope, rest: rest, comment: comment}
        %{acc | tokens: [token | acc.tokens]}

      nil ->
        unknown_verb(comment, acc, prefixes)
    end
  end

  defp directive(text, prefix) do
    regex = ~r/\A#\s*#{Regex.escape(prefix)}(?:-(?<scope>file|start|end))?(?![\w-])(?<rest>.*)\z/s

    case Regex.named_captures(regex, text) do
      %{"scope" => "", "rest" => rest} -> {prefix, :line, rest}
      %{"scope" => scope, "rest" => rest} -> {prefix, String.to_existing_atom(scope), rest}
      nil -> nil
    end
  end

  defp unknown_verb(comment, acc, prefixes) do
    namespaces = prefixes |> Enum.map(&namespace/1) |> Enum.uniq()

    case Enum.find(namespaces, &Regex.match?(~r/\A#\s*#{Regex.escape(&1)}/, comment.text)) do
      nil ->
        acc

      namespace ->
        message = "#{String.trim(comment.text)}: not a known #{namespace} directive"
        %{acc | warnings: [issue(:unknown_verb, message, comment.line) | acc.warnings]}
    end
  end

  defp namespace(prefix) do
    case String.split(prefix, ":", parts: 2) do
      [ns, _verb] -> ns <> ":"
      [ns] -> ns
    end
  end

  # Regions and targets ----------------------------------------------------------------

  defp pair(tokens, kinds, acc) do
    {directives, open, acc} = Enum.reduce(tokens, {[], nil, acc}, &pair_token(&1, &2, kinds))

    acc =
      if open,
        do: error(acc, :unterminated_region, "#{label(open)} is never closed", open.comment.line),
        else: acc

    %{
      directives: Enum.reverse(directives),
      errors: Enum.reverse(acc.errors),
      warnings: Enum.reverse(acc.warnings)
    }
  end

  defp pair_token(%{scope: :start} = token, {directives, nil, acc}, _kinds),
    do: {directives, token, acc}

  defp pair_token(%{scope: :start} = token, {directives, open, acc}, _kinds) do
    message =
      "#{label(token)} inside the region opened at line #{open.comment.line}; regions do not nest"

    {directives, open, error(acc, :nested_region, message, token.comment.line)}
  end

  defp pair_token(%{scope: :end} = token, {directives, nil, acc}, _kinds) do
    message = "#{label(token)} without a preceding #{token.prefix}-start"
    {directives, nil, error(acc, :unmatched_end, message, token.comment.line)}
  end

  defp pair_token(
         %{scope: :end, prefix: prefix} = token,
         {directives, %{prefix: prefix} = open, acc},
         _kinds
       ) do
    build(open, %{first: open.comment.line, last: token.comment.line}, {directives, nil, acc})
  end

  # An end of another prefix does not close the region: the region stays open for its
  # own end, and this end is reported where it is.
  defp pair_token(%{scope: :end} = token, {directives, open, acc}, _kinds) do
    message =
      "#{label(token)} cannot close the #{open.prefix}-start region opened at line " <>
        "#{open.comment.line}"

    {directives, open, error(acc, :unmatched_end, message, token.comment.line)}
  end

  defp pair_token(%{scope: :file} = token, state, _kinds), do: build(token, %{}, state)

  defp pair_token(%{scope: :line} = token, state, kinds) do
    build(token, %{first: target(token.comment, kinds), last: nil}, state)
  end

  defp build(token, range, {directives, open, acc}) do
    {filter, reason, acc} = rest(token, acc)

    directive = %Directive{
      prefix: token.prefix,
      scope: if(token.scope == :start, do: :region, else: token.scope),
      comment_line: token.comment.line,
      first: Map.get(range, :first),
      last: Map.get(range, :last),
      filter: filter,
      reason: reason
    }

    {[directive | directives], open, acc}
  end

  defp label(token),
    do: "# #{token.prefix}" <> if(token.scope == :line, do: "", else: "-#{token.scope}")

  # A comment after code covers its own line; a comment on its own line the next code
  # line.
  defp target(comment, kinds) do
    case Map.get(kinds, comment.line) do
      :code -> comment.line
      _other -> next_code(comment.line + 1, kinds)
    end
  end

  defp next_code(line, kinds) do
    case Map.get(kinds, line) do
      :code -> line
      :comment -> next_code(line + 1, kinds)
      _blank_or_end -> nil
    end
  end

  defp line_kinds(lines) do
    lines
    |> Enum.with_index(1)
    |> Map.new(fn {text, n} -> {n, line_kind(String.trim(text))} end)
  end

  defp line_kind(""), do: :blank
  defp line_kind("#" <> _rest), do: :comment
  defp line_kind(_code), do: :code

  # Filter and reason --------------------------------------------------------------------

  defp rest(token, acc) do
    line = token.comment.line

    {filter, reason, acc} =
      case Regex.named_captures(~r/\A\[(?<families>[^\]]*)\](?<reason>.*)\z/s, token.rest) do
        %{"families" => families, "reason" => reason} -> filter(families, reason, line, acc)
        nil -> {nil, token.rest, acc}
      end

    reason = String.trim(reason)
    {filter, reason, require_reason(token, reason, acc)}
  end

  defp require_reason(%{prefix: @reason_required, scope: scope} = token, "", acc)
       when scope != :end,
       do:
         error(
           acc,
           :missing_reason,
           "#{label(token)} needs a reason after the filter",
           token.comment.line
         )

  defp require_reason(_token, _reason, acc), do: acc

  defp filter(families, reason, line, acc) do
    items = families |> String.split(",") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))

    if items == [] do
      {[], reason, warning(acc, :empty_filter, "empty ignore filter matches nothing", line)}
    else
      {filter, acc} = Enum.flat_map_reduce(items, acc, &filter_item(&1, &2, line))
      {filter, reason, acc}
    end
  end

  defp filter_item(item, acc, line) do
    case Regex.run(~r/\A([a-z_]+)(?::(\S+))?\z/, item) do
      [_all, family] ->
        family_item(family, nil, acc, line)

      [_all, family, label] ->
        family_item(family, label, acc, line)

      nil ->
        {[],
         warning(acc, :malformed_filter, "malformed ignore filter item #{inspect(item)}", line)}
    end
  end

  defp family_item(name, label, acc, line) do
    case Enum.find(Catalog.families(), &(Atom.to_string(&1) == name)) do
      nil ->
        {[],
         warning(
           acc,
           :unknown_family,
           "unknown operator family #{inspect(name)} in ignore filter",
           line
         )}

      family ->
        label_item(family, label, acc, line)
    end
  end

  defp label_item(family, nil, acc, _line), do: {[{family, nil}], acc}

  defp label_item(family, label, acc, line) do
    case Enum.find(Registry.variants(family), &(String.downcase(&1) == String.downcase(label))) do
      nil ->
        known = family |> Registry.variants() |> Enum.join(", ")

        message =
          "unknown label #{inspect(label)} for #{family} (known: #{if known == "", do: "none", else: known})"

        {[], error(acc, :unknown_label, message, line)}

      variant ->
        {[{family, variant}], acc}
    end
  end

  defp issue(code, message, line), do: %{code: code, message: message, line: line}

  defp error(acc, code, message, line),
    do: %{acc | errors: [issue(code, message, line) | acc.errors]}

  defp warning(acc, code, message, line),
    do: %{acc | warnings: [issue(code, message, line) | acc.warnings]}

  # Matching -----------------------------------------------------------------------------

  @doc """
  The directive that ignores a mutant on `line` of `family` with `variant`, or `nil`.
  Returns the directive's index in `directives` too, so callers can track use.
  """
  @spec resolve([Directive.t()], pos_integer(), atom(), String.t() | nil) ::
          {non_neg_integer(), Directive.t()} | nil
  def resolve(directives, line, family, variant) do
    directives
    |> Enum.with_index()
    |> Enum.flat_map(&candidate(&1, line, family, variant))
    |> Enum.min_by(fn {rank, i, d} -> {-rank, scope_rank(d.scope), d.comment_line, i} end, fn ->
      nil
    end)
    |> case do
      nil -> nil
      {_rank, i, directive} -> {i, directive}
    end
  end

  defp candidate({directive, i}, line, family, variant) do
    rank = specificity(directive, family, variant)
    if rank != nil and covers?(directive, line), do: [{rank, i, directive}], else: []
  end

  defp covers?(%Directive{scope: :file}, _line), do: true
  defp covers?(%Directive{scope: :line, first: first}, line), do: first == line

  defp covers?(%Directive{scope: :region, first: first, last: last}, line),
    do: line >= first and line <= last

  defp specificity(%Directive{filter: nil}, _family, _variant), do: 0

  defp specificity(%Directive{filter: filter}, family, variant) do
    filter
    |> Enum.flat_map(fn
      {^family, nil} ->
        [1]

      {^family, label} ->
        if variant != nil and String.downcase(label) == String.downcase(variant),
          do: [2],
          else: []

      _other ->
        []
    end)
    |> Enum.max(fn -> nil end)
  end

  defp scope_rank(:line), do: 0
  defp scope_rank(:region), do: 1
  defp scope_rank(:file), do: 2

  @doc "Warnings for the directives (by index) that ignored no mutant."
  @spec unused([Directive.t()], MapSet.t(non_neg_integer())) :: [issue()]
  def unused(directives, used) do
    for {directive, i} <- Enum.with_index(directives), not MapSet.member?(used, i) do
      issue(
        :unused,
        "#{label(%{prefix: directive.prefix, scope: token_scope(directive.scope)})} ignores nothing",
        directive.comment_line
      )
    end
  end

  defp token_scope(:region), do: :start
  defp token_scope(scope), do: scope

  @doc "The ignore map of a mutant (`Juggernaut.Mutant.ignore`)."
  @spec to_mutant_ignore(Directive.t()) :: Juggernaut.Mutant.ignore()
  def to_mutant_ignore(%Directive{} = directive) do
    %{
      prefix: directive.prefix,
      scope: directive.scope,
      filter: Enum.map(directive.filter || [], &filter_text/1),
      reason: directive.reason,
      line: directive.comment_line
    }
  end

  defp filter_text({family, nil}), do: Atom.to_string(family)
  defp filter_text({family, label}), do: "#{family}:#{label}"
end
