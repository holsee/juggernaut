defmodule Juggernaut.View.DryRun do
  @moduledoc """
  The mutant inventory of `mix juggernaut --dry-run` (design notes §3): counts by file and
  by operator, ignored mutants, compile-time sites that are not mutated, and the ignore
  and routing warnings.

  `human` is a table; `agent` and `json` are one JSON document, keys in a stable order:

      {"format":1,"kind":"plan","lane":"gate","scope":{"kind":"full","ref":null,"core":false},
       "counts":{"files":2,"mutants":40,"ignored":3,"compile_time":1},
       "by_file":[{"file":"lib/a.ex","mutants":30,"ignored":3,"compile_time":1,
                   "by_operator":{"integer":12,...}}],
       "by_operator":{"integer":20,...},"warnings":[...],
       "size":{"mutants":37,"plan_limit":5000,"over":false,
               "estimate":{"runs":3,"per_mutant_ms":{"p50":30,"min":12,"max":90},
                           "fixed_ms":21000,"wall_ms":{"p50":22110,"min":21444,"max":24330}}}}

  Operators are listed in registry order. Ignored mutants are counted under their
  operator and in `ignored`; `mutants` counts every mutant, ignored included.

  `counts.files` counts every file the plan holds, a file with no mutant (only comments,
  say) included; the human text names it `files planned`, beside the files `with mutants`.
  A run's `summary.scope.files` counts only the files with mutants, so the two can differ.

  `size` is the size guard's view of the plan (`Juggernaut.Plan.Size`): the mutants a
  run would run (not ignored), `plan_limit` (`"none"` when unset), whether the plan is
  `over` it (a run then needs `--size-ok`), and the estimate [E] from the run history
  (`null` with no recorded run to estimate from).
  """

  alias Jason.OrderedObject
  alias Juggernaut.Operators.Registry
  alias Juggernaut.Plan.Size
  alias Juggernaut.View

  @type input :: %{
          lane: atom(),
          scope: Juggernaut.Run.scope(),
          inventory: Juggernaut.Plan.inventory(),
          size: size()
        }

  @typedoc "The size guard's view of a plan (`size/3`)."
  @type size :: %{
          mutants: non_neg_integer(),
          plan_limit: pos_integer() | :none,
          estimate: Size.estimate() | nil
        }

  @doc """
  The `size` of a dry run: the mutants of `inventory` that would run, `limit`
  (`plan_limit`) and the estimate from the history `records` (oldest first).
  """
  @spec size(Juggernaut.Plan.inventory(), pos_integer() | :none, [map()]) :: size()
  def size(inventory, limit, records) do
    mutants = Size.mutants(inventory)
    %{mutants: mutants, plan_limit: limit, estimate: Size.estimate(records, mutants)}
  end

  @doc """
  Prints the inventory on stdout in `format`: `agent` and `json` print the JSON
  document, `markdown` the human text in a fenced block, `human` and `github` the text.
  """
  @spec print(input(), atom()) :: :ok
  def print(input, format) when format in [:agent, :json],
    do: Mix.shell().info(Jason.encode!(document(input)))

  def print(input, :markdown), do: Mix.shell().info("```text\n" <> human(input) <> "\n```")
  def print(input, _format), do: Mix.shell().info(human(input))

  @doc "The inventory as a JSON-ready ordered document."
  @spec document(input()) :: OrderedObject.t()
  def document(%{lane: lane, scope: scope, inventory: inventory} = input) do
    files = rows(inventory)

    OrderedObject.new([
      {"format", 1},
      {"kind", "plan"},
      {"lane", Atom.to_string(lane)},
      {"scope",
       OrderedObject.new([
         {"kind", Atom.to_string(scope.kind)},
         {"ref", scope.ref},
         {"core", Map.get(scope, :core, false)}
       ])},
      {"counts", counts_document(counts(inventory, files))},
      {"by_file", Enum.map(files, &file_document/1)},
      {"by_operator", operators(inventory.mutants)},
      {"warnings", Enum.map(inventory.warnings, &issue_document/1)},
      {"size", size_document(input.size)}
    ])
  end

  defp size_document(size) do
    OrderedObject.new([
      {"mutants", size.mutants},
      {"plan_limit", if(size.plan_limit == :none, do: "none", else: size.plan_limit)},
      {"over", over?(size)},
      {"estimate", estimate_document(size.estimate)}
    ])
  end

  defp estimate_document(nil), do: nil

  defp estimate_document(estimate) do
    OrderedObject.new([
      {"runs", estimate.runs},
      {"per_mutant_ms", range_document(estimate.per_mutant_ms)},
      {"fixed_ms", estimate.fixed_ms},
      {"wall_ms", range_document(estimate.wall_ms)}
    ])
  end

  defp range_document(range),
    do: OrderedObject.new([{"p50", range.p50}, {"min", range.min}, {"max", range.max}])

  defp over?(%{plan_limit: :none}), do: false
  defp over?(%{mutants: mutants, plan_limit: limit}), do: mutants > limit

  defp size_lines(size) do
    over =
      if over?(size),
        do: ["over plan_limit (#{size.plan_limit}): a run needs --size-ok or a narrower scope"],
        else: []

    [Size.estimate_text(size.estimate) | over]
  end

  defp counts_document(counts) do
    OrderedObject.new(
      for key <- [:files, :mutants, :ignored, :compile_time],
          do: {Atom.to_string(key), Map.fetch!(counts, key)}
    )
  end

  defp file_document(row) do
    OrderedObject.new([
      {"file", row.file},
      {"mutants", row.mutants},
      {"ignored", row.ignored},
      {"compile_time", row.compile_time},
      {"by_operator", operators(row.list)}
    ])
  end

  defp issue_document(issue) do
    OrderedObject.new([
      {"code", Atom.to_string(issue.code)},
      {"message", issue.message},
      {"file", issue.file},
      {"line", issue.line}
    ])
  end

  @doc "The inventory as human-readable text."
  @spec human(input()) :: String.t()
  def human(%{lane: lane, scope: scope, inventory: inventory} = input) do
    files = rows(inventory)
    counts = counts(inventory, files)

    header =
      [
        "Dry run: #{lane} lane, scope #{scope_text(scope)}, #{counts.files} files planned, " <>
          "#{Enum.count(files, &(&1.mutants > 0))} with mutants",
        "#{counts.mutants} mutants (#{counts.ignored} ignored), " <>
          "#{counts.compile_time} compile-time sites not mutated"
      ] ++ size_lines(input.size)

    sections = [
      table(
        ["file", "mutants", "ignored", "compile-time"],
        Enum.map(files, &[&1.file, &1.mutants, &1.ignored, &1.compile_time])
      ),
      table(
        ["operator", "mutants"],
        Enum.map(operators(inventory.mutants).values, &Tuple.to_list/1)
      ),
      warnings(inventory.warnings)
    ]

    Enum.join(header, "\n") <>
      "\n\n" <> (sections |> Enum.reject(&(&1 == "")) |> Enum.join("\n\n"))
  end

  defp scope_text(scope), do: kind_text(scope) <> View.core_text(scope)

  defp kind_text(%{kind: kind, ref: nil}), do: Atom.to_string(kind)
  defp kind_text(%{kind: kind, ref: ref}), do: "#{kind} (#{ref})"

  defp rows(inventory) do
    by_file = Enum.group_by(inventory.mutants, & &1.file)

    for %{path: path, compile_time: compile_time} <- inventory.files do
      list = Map.get(by_file, path, [])

      %{
        file: path,
        list: list,
        mutants: length(list),
        ignored: Enum.count(list, & &1.ignore),
        compile_time: compile_time
      }
    end
  end

  defp counts(inventory, files) do
    %{
      files: length(files),
      mutants: length(inventory.mutants),
      ignored: Enum.count(inventory.mutants, & &1.ignore),
      compile_time: files |> Enum.map(& &1.compile_time) |> Enum.sum()
    }
  end

  defp operators(mutants) do
    mutants
    |> Enum.frequencies_by(& &1.operator)
    |> Enum.sort_by(fn {operator, _count} -> Registry.order(operator) end)
    |> Enum.map(fn {operator, count} -> {Atom.to_string(operator), count} end)
    |> OrderedObject.new()
  end

  defp table(_head, []), do: ""

  defp table(head, rows) do
    all = [head | Enum.map(rows, fn row -> Enum.map(row, &to_string/1) end)]

    widths =
      all
      |> Enum.zip_with(& &1)
      |> Enum.map(fn column -> column |> Enum.map(&String.length/1) |> Enum.max() end)

    Enum.map_join(all, "\n", &line(&1, widths))
  end

  defp line([first | rest], [width | widths]) do
    cells = Enum.zip_with(rest, widths, &String.pad_leading(&1, &2))
    Enum.join([String.pad_trailing(first, width) | cells], "  ") |> String.trim_trailing()
  end

  defp warnings([]), do: ""

  defp warnings(issues) do
    lines = Enum.map(issues, fn issue -> "  #{location(issue)}#{issue.message}" end)
    Enum.join(["warnings:" | lines], "\n")
  end

  defp location(%{file: nil}), do: ""
  defp location(%{file: file, line: nil}), do: "#{file}: "
  defp location(%{file: file, line: line}), do: "#{file}:#{line}: "
end
