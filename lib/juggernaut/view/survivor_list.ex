defmodule Juggernaut.View.SurvivorList do
  @moduledoc """
  The output of `mix juggernaut.survivors` (`DESIGN.md` §3) until the full views land: a
  run's survivors (`Juggernaut.View.Brief.survivors/2`), optionally only core ones,
  paged in their order (core first, then by file and line) and grouped by file, module
  or operator within the page.

  The agent document keeps the shape the full view uses: `{"format": 1, "kind":
  "survivors", "run_id", "group_by", "core_only", "counts", "groups": [{"key", "core",
  "total", "survivors"}], "page": {"page", "per_page", "pages", "total", "more",
  "past_end", "next"}}`, each survivor the agent mutant object
  (`Juggernaut.View.Brief.mutant/2`). Nothing is silently cut: `next` names the command
  for the next page, and a page past the end says which page is the last.
  """

  alias Juggernaut.Mutant
  alias Juggernaut.Run
  alias Juggernaut.View.Brief

  @type group_by :: :file | :module | :operator

  @doc """
  The listing of `run`. Options: `:group_by` (`:file`), `:core_only` (false), `:page`
  (1), `:per_page` (20), `:timeouts` (as `Juggernaut.View.Brief.survivors/2`).
  """
  @spec listing(Run.t(), keyword()) :: map()
  def listing(%Run{} = run, opts) do
    group_by = Keyword.get(opts, :group_by, :file)
    core_only? = Keyword.get(opts, :core_only, false)
    per_page = Keyword.get(opts, :per_page, 20)
    number = Keyword.get(opts, :page, 1)

    listed =
      run
      |> Brief.survivors(opts)
      |> Enum.filter(fn {mutant, _result} -> mutant.core? or not core_only? end)

    shown = listed |> Enum.drop((number - 1) * per_page) |> Enum.take(per_page)
    total = length(listed)
    pages = max(div(total + per_page - 1, per_page), 1)

    page = %{
      page: number,
      per_page: per_page,
      pages: pages,
      total: total,
      more: max(total - number * per_page, 0),
      past_end: total > 0 and number > pages
    }

    %{
      run_id: run.id,
      group_by: group_by,
      core_only: core_only?,
      listed: listed,
      groups: groups(shown, group_by),
      page: Map.put(page, :next, next(page, run.id, group_by, core_only?))
    }
  end

  # Groups in the order their first survivor comes on the page.
  defp groups(shown, group_by) do
    by_key = Enum.group_by(shown, &key(&1, group_by))

    for key <- shown |> Enum.map(&key(&1, group_by)) |> Enum.uniq() do
      survivors = Map.fetch!(by_key, key)

      %{
        key: key,
        core: Enum.any?(survivors, fn {mutant, _result} -> mutant.core? end),
        total: length(survivors),
        survivors: survivors
      }
    end
  end

  defp key({mutant, _result}, :file), do: mutant.file
  defp key({mutant, _result}, :module), do: inspect(mutant.module)
  defp key({mutant, _result}, :operator), do: Atom.to_string(mutant.operator)

  defp next(%{more: 0}, _run_id, _group_by, _core_only?), do: nil

  defp next(page, run_id, group_by, core_only?) do
    core = if core_only?, do: " --core-only", else: ""

    "mix juggernaut.survivors --run #{run_id} --page #{page.page + 1} " <>
      "--per-page #{page.per_page} --group-by #{group_by}#{core} --format agent"
  end

  @doc "The agent document of a listing (see the module doc)."
  @spec agent(map()) :: Jason.OrderedObject.t()
  def agent(listing) do
    ordered([
      {"format", 1},
      {"kind", "survivors"},
      {"run_id", listing.run_id},
      {"group_by", Atom.to_string(listing.group_by)},
      {"core_only", listing.core_only},
      {"counts", counts(listing.listed)},
      {"groups", Enum.map(listing.groups, &agent_group/1)},
      {"page",
       ordered(
         for key <- ~w(page per_page pages total more past_end next)a,
             do: {Atom.to_string(key), Map.fetch!(listing.page, key)}
       )}
    ])
  end

  defp counts(listed) do
    by_status = Enum.frequencies_by(listed, fn {_mutant, result} -> result.status end)

    ordered([
      {"listed", length(listed)},
      {"survived", Map.get(by_status, :survived, 0)},
      {"no_coverage", Map.get(by_status, :no_coverage, 0)},
      {"timeout", Map.get(by_status, :killed, 0)}
    ])
  end

  defp agent_group(group) do
    ordered([
      {"key", group.key},
      {"core", group.core},
      {"total", group.total},
      {"survivors", Enum.map(group.survivors, fn {m, r} -> Brief.mutant(m, r) end)}
    ])
  end

  @doc "The human text of a listing."
  @spec human(map()) :: String.t()
  def human(%{listed: []} = listing), do: "No survivors in run #{listing.run_id}."

  def human(%{page: %{past_end: true} = page} = listing),
    do:
      "Run #{listing.run_id} has #{page.total} survivors: page #{page.page} is past the end, " <>
        "the last is --page #{page.pages}."

  def human(listing) do
    page = listing.page

    header =
      "Survivors of run #{listing.run_id} (#{page.total}, page #{page.page} of #{page.pages}, " <>
        "by #{listing.group_by}):"

    lines =
      Enum.flat_map(listing.groups, fn group ->
        core = if group.core, do: ", core", else: ""
        ["#{group.key} (#{group.total}#{core})" | Enum.map(group.survivors, &line/1)]
      end)

    more = if page.more > 0, do: ["#{page.more} more, see --page #{page.page + 1}"], else: []
    Enum.join([header | lines] ++ more, "\n")
  end

  defp line({mutant, result}),
    do:
      "  #{mutant.id}  #{mutant.file}:#{Mutant.line(mutant)}  #{mutant.operator}  " <>
        "[#{result.status}, selection #{result.selection}]"

  defp ordered(pairs), do: Jason.OrderedObject.new(pairs)
end
