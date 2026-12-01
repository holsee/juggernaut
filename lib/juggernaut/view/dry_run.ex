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
       "by_operator":{"integer":20,...},"warnings":[...]}

  Operators are listed in registry order. Ignored mutants are counted under their
  operator and in `ignored`; `mutants` counts every mutant, ignored included.
  """

  alias Jason.OrderedObject
  alias Juggernaut.Operators.Registry
  alias Juggernaut.View

  @type input :: %{
          lane: atom(),
          scope: Juggernaut.Run.scope(),
          inventory: Juggernaut.Plan.inventory()
        }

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
  def document(%{lane: lane, scope: scope, inventory: inventory}) do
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
      {"warnings", Enum.map(inventory.warnings, &issue_document/1)}
    ])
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
  def human(%{lane: lane, scope: scope, inventory: inventory}) do
    files = rows(inventory)
    counts = counts(inventory, files)

    header = [
      "Dry run: #{lane} lane, scope #{scope_text(scope)}, #{counts.files} files",
      "#{counts.mutants} mutants (#{counts.ignored} ignored), " <>
        "#{counts.compile_time} compile-time sites not mutated"
    ]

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
