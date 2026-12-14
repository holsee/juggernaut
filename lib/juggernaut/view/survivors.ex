defmodule Juggernaut.View.Survivors do
  @moduledoc """
  The survivors of a run, grouped (`mix juggernaut.survivors`, design notes §3): the
  mutants `Juggernaut.View.survivors/2` lists (survived, not covered, and timeouts when
  they are scored as survived), grouped by file, module or operator.

  Groups that hold a core mutant come first, then the others by name; inside a group the
  order is that of `View.survivors/2`. One page of the whole list is shown, and each group
  heading gives the group's total, so a group split across pages says so. When more
  survivors exist than the page, the output says how many and names the command for the
  next page with the same grouping, and a page past the end names the last page: nothing
  is cut silently.

  The `github` format prints every survivor as an annotation, as `mix juggernaut
  --format github` does; grouping and paging do not apply to it.

  The agent document is `{"format": 1, "kind": "survivors", "run_id", "group_by",
  "core_only", "counts", "groups": [{"key", "core", "total", "survivors"}], "page"}`, each
  survivor the agent survivor object (`Juggernaut.View.Agent.survivor/4`). Its `page` is
  `{"page", "per_page", "pages", "total", "more", "past_end", "next"}`: `pages` is the
  number of the last page and `past_end` is true for a page after it.
  """

  alias Juggernaut.Mutant
  alias Juggernaut.Run
  alias Juggernaut.View
  alias Juggernaut.View.Agent
  alias Juggernaut.View.Github
  alias Juggernaut.View.Human
  alias Juggernaut.View.JSON
  alias Juggernaut.View.Markdown
  alias Juggernaut.View.Unfinished

  @type group_by :: :file | :module | :operator
  @type listing :: [group_by: group_by(), core_only: boolean()]

  @doc """
  Renders the survivors of `run` in `format`. `listing` holds `group_by` (default
  `:file`) and `core_only` (default `false`); `opts` are view options.
  """
  @spec render(
          :human | :agent | :markdown | :github,
          Run.t(),
          keyword() | View.options(),
          keyword()
        ) ::
          iodata()
  def render(format, %Run{} = run, opts, listing \\ []) do
    opts = View.options!(opts)
    group_by = Keyword.get(listing, :group_by, :file)
    core_only = Keyword.get(listing, :core_only, false)
    run = if core_only, do: %{run | mutants: Enum.filter(run.mutants, & &1.core?)}, else: run
    do_render(format, run, opts, {group_by, core_only})
  end

  defp do_render(:github, run, opts, _listing),
    do: [github_warning(opts.unfinished_run, run), Github.mutants(run, opts)]

  defp do_render(format, run, opts, {group_by, _core_only} = listing) do
    survivors = View.survivors(run, opts)
    core = for s <- survivors, core?(s), into: MapSet.new(), do: key(s, group_by)

    listed =
      Enum.sort_by(survivors, &{not MapSet.member?(core, key(&1, group_by)), key(&1, group_by)})

    {shown, page} = View.page(listed, opts.page, opts.per_page)
    totals = Enum.frequencies_by(listed, &key(&1, group_by))

    groups =
      shown |> Enum.chunk_by(&key(&1, group_by)) |> Enum.map(&group(&1, group_by, totals, core))

    next = if page.more > 0, do: next(run, page, format, listing)
    format(format, run, %{groups: groups, page: page, next: next, listed: listed}, opts, listing)
  end

  defp core?({%Mutant{core?: core?}, _result, _status}), do: core?

  @doc "The group a survivor belongs to under `group_by`."
  @spec key(View.survivor(), group_by()) :: String.t()
  def key({%Mutant{file: file}, _result, _status}, :file), do: file
  def key({%Mutant{module: module}, _result, _status}, :module), do: inspect(module)

  def key({%Mutant{operator: operator}, _result, _status}, :operator),
    do: Atom.to_string(operator)

  defp group([first | _] = survivors, group_by, totals, core) do
    key = key(first, group_by)

    %{
      key: key,
      core: MapSet.member?(core, key),
      total: Map.fetch!(totals, key),
      survivors: survivors
    }
  end

  defp next(run, page, format, {group_by, core_only}) do
    View.next_page_command(run.id, page, if(format == :human, do: nil, else: format)) <>
      if(group_by == :file, do: "", else: " --group-by #{group_by}") <>
      if(core_only, do: " --core-only", else: "")
  end

  defp format(:agent, run, listing, opts, {group_by, core_only}) do
    doc =
      JSON.object(
        [{"format", 1}, {"kind", "survivors"}, {"run_id", run.id}] ++
          Unfinished.fields(opts.unfinished_run) ++
          [
            {"group_by", group_by},
            {"core_only", core_only},
            {"counts", counts(listing.listed)},
            {"groups", Enum.map(listing.groups, &agent_group(&1, opts))},
            {"page", page(listing.page, listing.next)}
          ]
      )

    [JSON.encode!(doc), ?\n]
  end

  defp format(:human, run, listing, opts, {group_by, _}), do: human(run, listing, opts, group_by)

  defp format(:markdown, run, listing, opts, {group_by, _}),
    do: [markdown(run, listing, group_by), markdown_warning(opts.unfinished_run, run)]

  defp github_warning(nil, _run), do: []

  defp github_warning(unfinished, run) do
    message = Unfinished.message(unfinished, run.id)
    ["::warning title=Juggernaut::", Github.escape_data(message), ?\n]
  end

  defp markdown_warning(nil, _run), do: []

  defp markdown_warning(unfinished, run),
    do: ["\n**Warning:** ", Unfinished.message(unfinished, run.id), ".\n"]

  defp counts(listed) do
    counts = Enum.frequencies_by(listed, &elem(&1, 2))

    JSON.object(
      Enum.map([:survived, :no_coverage, :timeout], &{Atom.to_string(&1), Map.get(counts, &1, 0)})
    )
  end

  defp agent_group(group, opts) do
    JSON.object([
      {"key", group.key},
      {"core", group.core},
      {"total", group.total},
      {"survivors", Enum.map(group.survivors, fn {m, r, s} -> Agent.survivor(m, r, s, opts) end)}
    ])
  end

  defp page(page, next) do
    JSON.object([
      {"page", page.page},
      {"per_page", page.per_page},
      {"pages", pages(page)},
      {"total", page.total},
      {"more", page.more},
      {"past_end", past_end?(page)},
      {"next", next}
    ])
  end

  defp pages(page), do: View.last_page(page)

  # Past the end when the page starts after the last survivor; with no survivors there is
  # no last page, so no page is past it.
  defp past_end?(%{page: page, per_page: per_page, total: total}),
    do: total > 0 and (page - 1) * per_page >= total

  defp human(run, %{page: %{total: 0}}, _opts, _group_by), do: "No survivors in run #{run.id}.\n"

  defp human(run, listing, opts, group_by) do
    [
      IO.ANSI.format(
        [
          :bright,
          "Survivors of run #{run.id}: #{tally(listing.listed)}, by #{group_by}",
          :reset,
          "\n\n"
        ],
        opts.ansi
      ),
      Enum.map(listing.groups, &human_group(&1, opts)),
      past_end(listing.page, "", "\n"),
      more(listing, "#{listing.page.more} more, see --page #{listing.page.page + 1} (", ")\n")
    ]
  end

  defp tally(listed) do
    counts = Enum.frequencies_by(listed, &elem(&1, 2))

    [survived: "survived", no_coverage: "not covered", timeout: "timeouts scored as survived"]
    |> Enum.filter(fn {status, _} -> Map.has_key?(counts, status) end)
    |> Enum.map_join(", ", fn {status, label} -> "#{counts[status]} #{label}" end)
  end

  defp human_group(group, opts) do
    tag = if group.core, do: "  core", else: ""

    heading =
      "#{group.key}#{tag}  (#{View.count(group.total, "survivor", "survivors")}#{split(group)})\n\n"

    [
      IO.ANSI.format([:bright, heading, :reset], opts.ansi),
      Enum.map(group.survivors, fn {m, r, s} -> [Human.survivor(m, r, s, opts), ?\n] end)
    ]
  end

  defp split(%{total: total, survivors: shown}) when length(shown) < total,
    do: ", #{length(shown)} on this page"

  defp split(_group), do: ""

  # A page past the last one says so, with the number of pages, rather than show nothing.
  defp past_end(page, prefix, suffix) do
    if past_end?(page) do
      pages = pages(page)

      [
        prefix,
        "Page #{page.page} is past the end: #{View.count(page.total, "survivor", "survivors")} " <>
          "fill #{View.count(pages, "page", "pages")} of #{page.per_page}, the last is --page #{pages}",
        suffix
      ]
    else
      []
    end
  end

  defp more(%{next: nil}, _prefix, _suffix), do: []
  defp more(%{next: next}, prefix, suffix), do: [prefix, next, suffix]

  defp markdown(run, %{page: %{total: 0}}, _group_by),
    do: "## Survivors of run `#{run.id}`\n\nNone.\n"

  defp markdown(run, listing, group_by) do
    [
      "## Survivors of run `#{run.id}`\n\n",
      "#{tally(listing.listed)}, by #{group_by}.\n\n",
      Enum.map(listing.groups, fn group ->
        tag = if group.core, do: " (core)", else: ""

        [
          "### `#{group.key}`#{tag} (#{group.total}#{split(group)})\n\n",
          Enum.map(group.survivors, &Markdown.survivor/1)
        ]
      end),
      past_end(listing.page, "_", "._\n"),
      more(listing, "_#{listing.page.more} more, see `", "`._\n")
    ]
  end
end
