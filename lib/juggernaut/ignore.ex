defmodule Juggernaut.Ignore do
  @moduledoc """
  Ignore comments (design notes §8.3): Mutare's grammar under each configured prefix
  (default `juggernaut:ignore` and `mutare:ignore`; `mutare:ignore` in the default is
  deprecated, and `Juggernaut.Plan.inventory/3` warns of each run that honours one, HOL-217).

    * `# <prefix>` covers one line: its own line when it follows code, else the next code
      line, reading through comment lines (a blank line ends the search, and the directive
      then covers nothing);
    * `# <prefix>-start` ... `# <prefix>-end` cover every line between them, both
      included; regions do not nest;
    * `# <prefix>-file` covers the whole file.

  Right after the verb, an optional `[family, family:label, ...]` filter, then the
  reason. A directive matches a mutant when it covers the mutant's first line and the
  filter is absent or names its family (and, with a label, its variant,
  case-insensitively). When several match, the most specific filter wins (label, then
  family, then none), then the narrowest scope (line, region, file), then the earliest
  comment.

  Errors (exit 2): an unpaired or nested region marker, an end marker of
  another prefix than the open start, an unknown label for a known
  family, and a `juggernaut:ignore` directive without a reason (Juggernaut's own prefix
  requires one; `mutare:ignore` keeps Mutare's rule). Warnings: a directive that ignores
  nothing, an unknown family, a malformed filter item (a family not written in lower case
  letters and underscores, or an empty label or one holding a space or tab) or an empty
  filter, and a comment that claims a prefix's namespace with
  an unknown verb (`# mutare:ingore`). Under `strict_ignores` warnings are errors too.
  """

  alias Juggernaut.Ignore.Directive
  alias Juggernaut.Operators.Catalog
  alias Juggernaut.Operators.Registry

  @reason_required "juggernaut:ignore"

  # Lower is better: a filter's specificity and a directive's scope.
  @specificity %{label: 0, family: 1, any: 2}
  @scopes %{line: 0, region: 1, file: 2}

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
    namespaces = Enum.map(prefixes, &namespace/1)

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
    build(open, open.comment.line, token.comment.line, {directives, nil, acc})
  end

  # An end of another prefix does not close the region: the region stays open for its
  # own end, and this end is reported where it is.
  defp pair_token(%{scope: :end} = token, {directives, open, acc}, _kinds) do
    message =
      "#{label(token)} cannot close the #{open.prefix}-start region opened at line " <>
        "#{open.comment.line}"

    {directives, open, error(acc, :unmatched_end, message, token.comment.line)}
  end

  defp pair_token(%{scope: :file} = token, state, _kinds), do: build(token, nil, nil, state)

  defp pair_token(%{scope: :line} = token, state, kinds),
    do: build(token, next_code(token.comment.line, kinds), nil, state)

  # An end marker never gets here: its region is built from its start.
  defp build(token, first, last, {directives, open, acc}) do
    {filter, reason, acc} = rest(token, acc)

    directive = %Directive{
      prefix: token.prefix,
      scope: if(token.scope == :start, do: :region, else: token.scope),
      comment_line: token.comment.line,
      comment_column: Map.get(token.comment, :column),
      first: first,
      last: last,
      filter: filter,
      reason: reason
    }

    {[directive | directives], open, acc}
  end

  defp label(token),
    do: "# #{token.prefix}" <> if(token.scope == :line, do: "", else: "-#{token.scope}")

  # A comment after code covers its own line; a comment on its own line the next code
  # line.
  defp next_code(line, kinds) do
    cond do
      MapSet.member?(kinds.code, line) -> line
      MapSet.member?(kinds.comment, line) -> next_code(line + 1, kinds)
      true -> nil
    end
  end

  # The numbers of the code lines and of the comment-only lines; a blank line is neither.
  defp line_kinds(lines) do
    trimmed = lines |> Enum.map(&String.trim/1) |> Enum.with_index(1)

    %{
      code: for({text, n} <- trimmed, code?(text), into: MapSet.new(), do: n),
      comment: for({"#" <> _rest, n} <- trimmed, into: MapSet.new(), do: n)
    }
  end

  defp code?(text), do: text != "" and not String.starts_with?(text, "#")

  # Filter and reason --------------------------------------------------------------------

  # A filter is a `[...]` right after the verb; without its `]` it is part of the reason.
  defp rest(token, acc) do
    {filter, reason, acc} =
      with "[" <> bracketed <- token.rest,
           [families, reason] <- String.split(bracketed, "]", parts: 2) do
        filter(families, reason, token.comment.line, acc)
      else
        _no_filter -> {nil, token.rest, acc}
      end

    reason = String.trim(reason)
    {filter, reason, require_reason(token, reason, acc)}
  end

  defp require_reason(%{prefix: @reason_required} = token, "", acc),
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
    {name, label} =
      case String.split(item, ":", parts: 2) do
        [name] -> {name, nil}
        [name, label] -> {name, label}
      end

    if family_name?(name) and (label == nil or label?(label)) do
      family_item(name, label, acc, line)
    else
      message = "malformed ignore filter item #{inspect(item)}"
      {[], warning(acc, :malformed_filter, message, line)}
    end
  end

  # A family is written in lower case letters and underscores; a label holds no space.
  defp family_name?(name),
    do: name != "" and Enum.all?(String.to_charlist(name), &(&1 in ?a..?z or &1 == ?_))

  defp label?(label), do: label != "" and not String.contains?(label, [" ", "\t"])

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

  # Registry variants are lower case, so the label is compared lower-cased.
  defp label_item(family, label, acc, line) do
    case Enum.find(Registry.variants(family), &(&1 == String.downcase(label))) do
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
    |> Enum.min_by(
      fn {specificity, i, d} ->
        {Map.fetch!(@specificity, specificity), Map.fetch!(@scopes, d.scope), d.comment_line, i}
      end,
      fn -> nil end
    )
    |> case do
      nil -> nil
      {_specificity, i, directive} -> {i, directive}
    end
  end

  defp candidate({directive, i}, line, family, variant) do
    specificity = specificity(directive, family, variant)

    if specificity != nil and covers?(directive, line),
      do: [{specificity, i, directive}],
      else: []
  end

  defp covers?(%Directive{scope: :file}, _line), do: true
  defp covers?(%Directive{scope: :line, first: first}, line), do: first == line

  defp covers?(%Directive{scope: :region, first: first, last: last}, line),
    do: line >= first and line <= last

  defp specificity(%Directive{filter: nil}, _family, _variant), do: :any

  # A filter's labels are registry variants, as a mutant's variant is.
  defp specificity(%Directive{filter: filter}, family, variant) do
    filter
    |> Enum.flat_map(fn
      {^family, nil} -> [:family]
      {^family, ^variant} -> [:label]
      _other -> []
    end)
    |> Enum.min_by(&Map.fetch!(@specificity, &1), fn -> nil end)
  end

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
