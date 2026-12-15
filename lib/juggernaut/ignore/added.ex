defmodule Juggernaut.Ignore.Added do
  @moduledoc """
  The ignore comments that are new in a run (`Juggernaut.Summary`'s `new_ignores`, HOL-597):
  those that now cover code, or operators, that no comment covered at the commit the run is
  compared with, so a reviewer is always shown what a change stopped testing.

  The parsed comments are compared, not the mutants they ignore: a run of changed clauses
  (`--since`) makes no mutant of the others, so a new `-file` comment would go unseen.

  What the run is compared with (`t:Juggernaut.Summary.ignores_since/0`):

    * a `--changed` or `--since` run: its base, the merge base of its ref and `HEAD`;
    * any other: the commit of the latest comparable run (`comparable/3`). A run on a dirty
      tree counts as its commit, so a comment not yet committed stays new;
    * nothing, when there is no such run or git cannot read its commit: the run then says
      that it did not compare, which is not the same as finding nothing new.

  A comment is new (`added/2`) when a line of code it covers was not covered, for each of
  the operators it names, at that commit. The lines of the two versions are paired by their
  text, so a comment that only moved with its code is not new, and one moved to other code
  is. Neither is one whose reason or prefix changed, or whose filter got narrower, on a line
  of its own or at the end of a line (that comment is cut off its line before the lines
  are paired, at the column the parser gives). On a line where that column misses the
  `#` (after a non-ASCII identifier whose graphemes are several code points:
  `Juggernaut.Ignore.Directive`), the line is kept whole, so such a comment reworded at
  the end of a line is named as new; an edit of the code is still seen. A line
  edited since, or written inside a region, is code it did not cover before. A `-file`
  comment covers the file whatever is written in it later, so it is new once. A comment that
  covers nothing is never new: the run warns that it ignores nothing.
  """

  alias Juggernaut.Ignore
  alias Juggernaut.Ignore.Directive
  alias Juggernaut.Mutator
  alias Juggernaut.Plan.Git

  @type version :: {[String.t()], [Directive.t()]}
  @type file :: %{path: String.t(), directives: [Directive.t()]}

  @doc """
  The new ignore comments among `files` (each with its directives now), as the documents
  show them, and what they were compared with; `{[], nil}` when there is nothing to compare
  with. `ctx`: the project's `root`, the ignore `prefixes`, `git` (a runner), the run's
  `scope`, `base` (the ref a scope without one takes), `argv`, and `records`, the run
  history.

  The comparison decides a report, never the run: when it fails (git cannot show a file,
  a file cannot be read, anything raises), the result is `{[], nil, why}`, not compared,
  for the run to warn of. `why` reads on after "not compared": "with <commit>: ..." or
  "because finding the commit to compare with failed: ...".
  """
  @spec find([file()], map()) ::
          {[map()], Juggernaut.Summary.ignores_since() | nil} | {[], nil, String.t()}
  def find(files, ctx) do
    case since(ctx.scope, ctx) do
      {:ok, since, commit} ->
        compare(Enum.reject(files, &(&1.directives == [])), since, commit, ctx)

      _nothing_to_compare_with ->
        {[], nil}
    end
  rescue
    exception ->
      {[], nil,
       "because finding the commit to compare with failed: " <> Exception.message(exception)}
  end

  defp compare(files, since, commit, ctx) do
    case entries(files, commit, ctx) do
      {:ok, entries} ->
        {entries, since}

      {:error, %{message: message}} ->
        {[], nil, "with #{since["commit"]}: " <> Git.without_hint(message)}

      {:error, reason} ->
        {[], nil, "with #{since["commit"]}: " <> describe(reason)}
    end
  rescue
    exception -> {[], nil, "with #{since["commit"]}: " <> Exception.message(exception)}
  end

  defp describe(reason) when is_binary(reason), do: reason
  defp describe(reason) when is_atom(reason), do: :file.format_error(reason) |> to_string()
  defp describe(reason), do: inspect(reason)

  defp since(%{kind: kind} = scope, ctx) when kind in [:changed, :since] do
    with {:ok, base} <- Git.merge_base(ctx.git, ctx.root, scope.ref || ctx.base),
         do: named(base, "base", nil, ctx)
  end

  defp since(scope, ctx) do
    with %{"commit" => commit, "run_id" => id} <- comparable(ctx.records, scope, ctx.argv),
         do: named(commit, "run", id, ctx)
  end

  # The commit as a run names its own (`Juggernaut.Engine.Checkout`); one that git cannot
  # read (a shallow clone, a rewritten branch) is nothing to compare with.
  defp named(commit, basis, run_id, ctx) do
    with {:ok, short} <-
           ctx.git.(
             ["rev-parse", "--verify", "--quiet", "--short=7", commit <> "^{commit}"],
             ctx.root
           ),
         do:
           {:ok, %{"commit" => String.trim(short), "basis" => basis, "run_id" => run_id}, commit}
  end

  @doc """
  The latest of the history `records` (oldest first) that a run of `scope` started with
  `argv` can be compared with, or nil: a scored run at a known commit that was a `--full`
  one, or for named files one of the same command.
  """
  @spec comparable([map()], %{kind: atom()}, [String.t()]) :: map() | nil
  def comparable(records, scope, argv) do
    records
    |> Enum.reverse()
    |> Enum.find(fn record ->
      record["exit_code"] in [0, 1] and is_binary(record["commit"]) and
        (record["scope"] == "full" or
           (scope.kind == :files and record["scope"] == "files" and record["argv"] == argv))
    end)
  end

  # With no comment to judge, git is not asked what changed.
  defp entries([], _commit, _ctx), do: {:ok, []}

  defp entries(files, commit, ctx) do
    with {:ok, changed} <- Git.changed_files(ctx.git, ctx.root, commit),
         {:ok, untracked} <- Git.untracked(ctx.git, ctx.root),
         {:ok, changes} <- Git.changes(ctx.git, ctx.root, commit) do
      touched = MapSet.new(changed ++ untracked)

      files
      |> Enum.filter(&MapSet.member?(touched, &1.path))
      |> Enum.reduce({:ok, []}, &add_entries(&1, &2, commit, changes, untracked, ctx))
    end
  end

  defp add_entries(_file, {:error, error}, _commit, _changes, _untracked, _ctx),
    do: {:error, error}

  defp add_entries(file, {:ok, acc}, commit, changes, untracked, ctx) do
    with {:ok, entries} <- file_entries(file, commit, changes, untracked, ctx),
         do: {:ok, acc ++ entries}
  end

  defp file_entries(file, commit, changes, untracked, ctx) do
    with {:ok, was} <- was(file.path, commit, changes, untracked, ctx),
         {:ok, source} <- read(ctx.root, file.path) do
      new = added({lines(source), file.directives}, was)
      {:ok, Enum.map(new, &entry(file.path, &1))}
    end
  end

  defp read(root, path) do
    case File.read(Path.join(root, path)) do
      {:ok, source} -> {:ok, source}
      # The file in the working tree, not at the commit.
      {:error, reason} -> {:error, "cannot read #{path} now: " <> describe(reason)}
    end
  end

  # A file's lines and directives at `commit`: those of its old path when it was renamed,
  # none when it was not there.
  defp was(path, commit, %{added: added, renamed: renamed}, untracked, ctx) do
    if not is_map_key(renamed, path) and (path in added or path in untracked) do
      {:ok, {[], []}}
    else
      with {:ok, source} <-
             Git.content(ctx.git, ctx.root, commit, Map.get(renamed, path, path)),
           do: {:ok, version(source, ctx)}
    end
  end

  # A version that is not valid UTF-8 (a Latin-1 file a change re-encodes) cannot be
  # parsed: it has no comments, so every comment now counts as new, which over-reports
  # and never hides one.
  defp version(source, ctx) do
    if String.valid?(source),
      do: {lines(source), Mutator.ignores(source, ctx.prefixes).directives},
      else: {[], []}
  end

  defp lines(source), do: String.split(source, "\n")

  @doc "The directives of the version `now` of a file that are new against the version `was`."
  @spec added(version(), version()) :: [Directive.t()]
  def added({now_lines, now}, {was_lines, was}) do
    texts = now_lines |> uncommented(now) |> Enum.map(&String.trim/1)
    before = was_lines |> uncommented(was) |> Enum.map(&String.trim/1) |> pairs(texts)
    code = for {text, line} <- Enum.with_index(texts, 1), code?(text), do: line
    Enum.filter(now, &new?(&1, was, before, code))
  end

  defp code?(text), do: text != "" and not String.starts_with?(text, "#")

  # The lines with each comment at the end of a line cut off, so that a line whose comment
  # alone changed (its reason, prefix, filter or spacing) pairs with its old self, and the
  # filters decide whether it is new.
  defp uncommented(lines, directives) do
    trailing =
      for %Directive{scope: :line, first: line, comment_line: line, comment_column: column} <-
            directives,
          into: %{},
          do: {line, column}

    if trailing == %{} do
      lines
    else
      lines
      |> Enum.with_index(1)
      |> Enum.map(fn {text, n} -> cut(text, trailing[n]) end)
    end
  end

  # The line up to the `#` at `column`, where the parser found the comment: never a `#` or
  # the prefix's text in a string before it. A line whose character there is not a `#` is
  # kept whole, which may over-report and never hides an edit.
  defp cut(text, nil), do: text

  defp cut(text, column) do
    case String.split_at(text, column - 1) do
      {code, "#" <> _comment} -> code
      _no_comment -> text
    end
  end

  # Past this many changed lines, between the head and the tail both versions share, a
  # diff costs seconds (Myers' is quadratic in the change): only the lines found once in
  # each version are paired then, and a comment on a line left unpaired counts as new.
  @diff_limit 1000

  # Each line that both versions have, its number now to its number then.
  defp pairs(was, now) do
    {head, was, now} = common_head(was, now, 0)
    {tail, was_middle, now_middle} = common_tail(was, now)
    from = head + 1

    same =
      for i <- 1..head//1, into: %{}, do: {i, i}

    # Once, not for each line of the tail: on a long file that took seconds.
    {now_tail, was_tail} = {from + length(now_middle) - 1, from + length(was_middle) - 1}
    same = for i <- 1..tail//1, into: same, do: {now_tail + i, was_tail + i}

    Map.merge(same, middle_pairs(was_middle, now_middle, from))
  end

  defp common_head([line | was], [line | now], n), do: common_head(was, now, n + 1)
  defp common_head(was, now, n), do: {n, was, now}

  defp common_tail(was, now) do
    {tail, was_rest, now_rest} = common_head(Enum.reverse(was), Enum.reverse(now), 0)
    {tail, Enum.reverse(was_rest), Enum.reverse(now_rest)}
  end

  defp middle_pairs(was, now, from) when length(was) + length(now) > @diff_limit do
    once = fn lines ->
      lines
      |> Enum.with_index(from)
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Map.filter(fn {text, at} -> match?([_], at) and code?(text) end)
    end

    was_once = once.(was)

    for {text, [n]} <- once.(now),
        {:ok, [w]} <- [Map.fetch(was_once, text)],
        into: %{},
        do: {n, w}
  end

  defp middle_pairs(was, now, from) do
    was
    |> List.myers_difference(now)
    |> Enum.reduce({from, from, %{}}, fn
      {:eq, lines}, {w, n, pairs} ->
        count = length(lines)
        same = for i <- 0..(count - 1), into: pairs, do: {n + i, w + i}
        {w + count, n + count, same}

      {:del, lines}, {w, n, pairs} ->
        {w + length(lines), n, pairs}

      {:ins, lines}, {w, n, pairs} ->
        {w, n + length(lines), pairs}
    end)
    |> elem(2)
  end

  defp new?(%Directive{scope: :file} = directive, was, _before, _code),
    do: not covered?(directive, :file, was)

  defp new?(directive, was, before, code) do
    directive
    |> covers(code)
    |> Enum.any?(&(not covered?(directive, Map.get(before, &1), was)))
  end

  defp covers(%Directive{scope: :line, first: nil}, _code), do: []
  defp covers(%Directive{scope: :line, first: line}, _code), do: [line]

  defp covers(%Directive{scope: :region, first: first, last: last}, code),
    do: Enum.filter(code, &(&1 in first..last))

  # Whether each operator `directive` names was ignored at `line` then (nil for a line that
  # was not there, `:file` for the whole file).
  defp covered?(directive, line, was) do
    there = Enum.filter(was, &there?(&1, line))

    Enum.all?(directive.filter || [:every], fn item ->
      Enum.any?(there, &names?(&1.filter, item))
    end)
  end

  defp there?(%Directive{scope: :file}, _line), do: true
  defp there?(_directive, line) when line in [nil, :file], do: false
  defp there?(%Directive{scope: :line, first: first}, line), do: first == line

  defp there?(%Directive{scope: :region, first: first, last: last}, line),
    do: line in first..last

  defp names?(nil, _item), do: true
  defp names?(_filter, :every), do: false
  defp names?(filter, {family, _label} = item), do: {family, nil} in filter or item in filter

  @doc "A new comment as the documents show it."
  @spec entry(String.t(), Directive.t()) :: %{String.t() => term()}
  def entry(path, %Directive{} = directive) do
    %{filter: filter, reason: reason} = Ignore.to_mutant_ignore(directive)

    %{
      "file" => path,
      "line" => directive.comment_line,
      "prefix" => directive.prefix,
      "filter" => if(directive.filter, do: filter),
      "reason" => if(reason != "", do: reason)
    }
  end
end
