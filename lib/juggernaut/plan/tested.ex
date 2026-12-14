defmodule Juggernaut.Plan.Tested do
  @moduledoc """
  The code that changed tests cover, which the `--changed` scope adds (design notes §3,
  HOL-138): a weakened test changes no source file, so without this the changed scope
  never runs again the code it guarded, and the gate passes.

  For each test file changed since the base (a `*_test.exs` file under the test paths,
  edited or deleted), the functions it ran sites of when it was last probed
  (`hit_functions` in the coverage index, `Juggernaut.Coverage.Index`), each with the
  clauses it has now. A record from before functions were kept gives its source files
  whole (`hit_sources`). A test file the index does not know (a fresh clone has no index)
  gives its conventional source file whole, when there is one (`test/a/b_test.exs` gives
  `lib/a/b.ex` under each of `paths`; `test/gates/x_test.exs` also gives `gates/x.ex` for
  a `gates` path, a test dir that mirrors the path by its name), and nothing otherwise:
  it is followed by name, not by what it ran, which `followed_by_name/6` lists so the run
  can say so (HOL-299). A renamed test whose old path the index knows is followed by that
  record, not by name.
  """

  alias Juggernaut.Cache.Footprint
  alias Juggernaut.Config
  alias Juggernaut.Coverage.Index
  alias Juggernaut.Mutator.ModuleScan

  @doc "The test files among `changed`: `*_test.exs` files under `test_paths`."
  @spec test_files([String.t()], [String.t()]) :: [String.t()]
  def test_files(changed, test_paths) do
    dirs = Enum.map(test_paths, &String.trim_trailing(&1, "/"))
    Enum.filter(changed, &(String.ends_with?(&1, "_test.exs") and under?(&1, dirs)))
  end

  @doc """
  The file plans (`t:Juggernaut.Plan.file_plan/0`) of the code the test files `tests`
  cover, by the coverage `index` (nil when there is none). `keep?` says whether a source
  file can be mutated (under `paths`, not excluded, present). `renamed` maps a renamed
  test's new path to its old one: a new path whose old path the index knows gives nothing
  of its own, as the old path, a changed (deleted) test too, gives what it covered.
  """
  @spec files(
          [String.t()],
          Config.t(),
          [String.t()],
          Index.t() | nil,
          (String.t() -> boolean()),
          %{String.t() => String.t()}
        ) :: [%{path: String.t(), lines: :all | MapSet.t(pos_integer())}]
  def files(tests, config, test_paths, index, keep?, renamed \\ %{}) do
    records = records(index)

    tests
    |> Enum.flat_map(&covered(&1, record(records, renamed, &1), config, test_paths))
    |> Enum.filter(fn {source, _functions} -> keep?.(source) end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.flat_map(fn {source, functions} -> plan(config.root, source, functions) end)
  end

  @doc """
  The test files among `tests` that the coverage `index` (nil when there is none) does not
  know, each with the conventional source files it is followed by (`files/6` plans them
  whole): those `keep?` keeps, in the order of `paths`, or none, when it is followed by
  nothing (HOL-299). Such a test is followed by its name, not by what it ran. A renamed
  test whose old path the index knows (`renamed`, as for `files/6`) is not among them.
  """
  @spec followed_by_name(
          [String.t()],
          Config.t(),
          [String.t()],
          Index.t() | nil,
          (String.t() -> boolean()),
          %{String.t() => String.t()}
        ) :: [%{test: String.t(), sources: [String.t()]}]
  def followed_by_name(tests, config, test_paths, index, keep?, renamed \\ %{}) do
    records = records(index)

    for test <- tests, record(records, renamed, test) == nil do
      %{test: test, sources: Enum.filter(conventional(test, config.paths, test_paths), keep?)}
    end
  end

  defp records(nil), do: %{}
  defp records(index), do: index.files

  # The index's record of `test`; `:renamed` for a rename's new path whose old path it
  # knows; nil when it knows neither.
  defp record(records, renamed, test) do
    case Map.fetch(records, test) do
      {:ok, record} ->
        record

      :error ->
        if Map.has_key?(records, Map.get(renamed, test)), do: :renamed
    end
  end

  # `{source, functions}` pairs: `:all`, or a list of function keys.
  defp covered(_test, :renamed, _config, _test_paths), do: []

  defp covered(_test, %{hit_functions: by_source}, _config, _test_paths),
    do: Map.to_list(by_source)

  defp covered(_test, %{hit_sources: sources}, _config, _test_paths),
    do: Enum.map(sources, &{&1, :all})

  defp covered(test, nil, config, test_paths),
    do: test |> conventional(config.paths, test_paths) |> Enum.map(&{&1, :all})

  # `test/a/b_test.exs` → `<path>/a/b.ex` for each of `paths`, and, when the test dir
  # mirrors a path by its name (`test/gates/x_test.exs` for the `gates` path), that file
  # itself (`gates/x.ex`).
  defp conventional(test, paths, test_paths) do
    case Enum.find(test_paths, &under?(test, [String.trim_trailing(&1, "/")])) do
      nil ->
        []

      dir ->
        relative = test |> Path.relative_to(dir) |> String.replace_suffix("_test.exs", ".ex")
        roots = Enum.map(paths, &String.trim_trailing(&1, "/"))
        mirrored = if under?(relative, roots), do: [relative], else: []
        # juggernaut:ignore[operand_swap] order only: files/5 groups the candidates by path
        mirrored ++ Enum.map(roots, &Path.join(&1, relative))
    end
  end

  # `functions`: what each test covers in `source`, `:all` or a list of function keys.
  defp plan(root, source, functions) do
    if Enum.member?(functions, :all),
      do: [%{path: source, lines: :all}],
      else: plan_functions(root, source, functions |> List.flatten() |> MapSet.new())
  end

  defp plan_functions(root, source, keys) do
    case lines(Path.join(root, source), keys) do
      :error -> [%{path: source, lines: :all}]
      lines -> if MapSet.size(lines) == 0, do: [], else: [%{path: source, lines: lines}]
    end
  end

  # The lines of the clauses of `keys` in `source` now (a file that does not parse is
  # taken whole: the inventory reports it).
  defp lines(path, keys) do
    with {:ok, text} <- File.read(path),
         {:ok, ast} <- Sourceror.parse_string(text) do
      for info <- ModuleScan.modules(ast),
          clause <- info.clauses,
          MapSet.member?(keys, Footprint.key(info.module, clause.name, clause.arity)),
          line <- clause.first_line..clause.last_line//1,
          into: MapSet.new(),
          do: line
    else
      _unreadable -> :error
    end
  end

  # A file under one of `dirs` (each given without its trailing slash).
  defp under?(file, dirs), do: Enum.any?(dirs, &String.starts_with?(file, &1 <> "/"))
end
