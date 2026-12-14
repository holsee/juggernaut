defmodule Juggernaut.Plan.Tested do
  @moduledoc """
  The code that changed tests cover, which the `--changed` scope adds (design notes §3,
  HOL-138): a weakened test changes no source file, so without this the changed scope
  never runs again the code it guarded, and the gate passes.

  For each test file changed since the base (a `*_test.exs` file under the test paths,
  edited or deleted), every function it was ever seen to run sites of (`seen` in the
  coverage index, `Juggernaut.Coverage.Index`), each with the clauses it has now; one that
  no longer exists gives nothing. The index's record of the test is not enough: a run
  probes the changed test and records what the weakened test covers, so the next run of the
  same gate would follow only that, and pass (HOL-461). A record from before functions
  were kept gives its source files whole.

  What was seen is only as good as the runs that saw it: one over some files (`--changed`,
  `--core`, `--files`) says nothing of what the test covered in the others, and one after
  the change nothing of what it covered before. So a content of the test counts only when
  a whole run (`--full`) probed it, under the rules that choose the mutants now, and only
  while the source files it ran then are there: the code of one that was moved is followed
  nowhere. One that was still there at the base does not matter, as what this branch moved
  or deleted is in its changed files (`knowledge/4`):

    * `:known` - a whole run probed the content the base has, with every test of it. So is a
      rename whose old path
      the index has seen (the old path, deleted, is a changed test too, and is judged by
      its own contents).
    * `:excluded` - one probed the content the base has, but ExUnit excluded some of its
      tests, so what only they covered was never seen.
    * `:older` - one probed another content than the current one, but not the base's; or
      the base's under other rules, when this branch changed the rules: no index built on
      the base can know them.
    * `:unknown` - none probed any content but the current one, as in an index first built
      on the branch, or built only by runs over some files.

  A test that is not `:known` is followed by name too: it gives its conventional source
  file whole, when there is one (`test/a/b_test.exs` gives `lib/a/b.ex` under each of
  `paths`; `test/gates/x_test.exs` also gives `gates/x.ex` for a `gates` path, a test dir
  that mirrors the path by its name). That is a guess, which `followed_by_name/5` lists so
  the run can say so (HOL-299); the plan does not ask it of a test added since the base,
  which cannot have weakened anything.
  """

  alias Juggernaut.Cache.Footprint
  alias Juggernaut.Config
  alias Juggernaut.Coverage.Index
  alias Juggernaut.Mutator.ModuleScan
  alias Juggernaut.Run

  @doc "The test files among `changed`: `*_test.exs` files under `test_paths`."
  @spec test_files([String.t()], [String.t()]) :: [String.t()]
  def test_files(changed, test_paths) do
    dirs = Enum.map(test_paths, &String.trim_trailing(&1, "/"))
    Enum.filter(changed, &(String.ends_with?(&1, "_test.exs") and under?(&1, dirs)))
  end

  @typedoc """
  What the coverage index says of a changed test: whether it knows what the test covered
  at the base (see the module doc), and all it was ever seen to cover. `gone`, for one it
  does not know: the source files that are gone, for which a content does not count.
  `new_rules`: a whole run probed it, but under other rules.
  """
  @type knowledge :: %{
          required(:how) => :known | :excluded | :older | :unknown,
          required(:covered) => %{String.t() => :all | [String.t()]},
          optional(:gone) => [String.t()],
          optional(:new_rules) => true
        }
  @typedoc """
  What `knowledge/4` asks of the project: a test's content hashes
  (`Juggernaut.Coverage.Index.content_hash/1`), `now` and at the `base` (nil when it was not
  there or cannot be read; asked only of a test that a whole run probed); the `rules` that
  choose the mutants (`Juggernaut.Config.mutant_rules/1`) and whether a file that can
  change them changed since the base (`rules_changed?`); and whether a source file is gone,
  from the tree and from the base (`gone?`).
  """
  @type facts :: %{
          now: (String.t() -> String.t()),
          base: (String.t() -> String.t() | nil),
          rules: String.t(),
          rules_changed?: boolean(),
          gone?: (String.t() -> boolean())
        }

  @doc """
  What the coverage `index` (nil when there is none) says of each of the changed `tests`.
  `renamed` maps a renamed test's new path to its old one.
  """
  @spec knowledge([String.t()], Index.t() | nil, %{String.t() => String.t()}, facts()) ::
          %{String.t() => knowledge()}
  def knowledge(tests, index, renamed, facts) do
    seen = Index.seen(index)

    Map.new(tests, fn test ->
      known = Map.get(seen, test, %{covered: %{}, whole: %{}})

      judged =
        if Map.has_key?(seen, Map.get(renamed, test)),
          do: %{how: :known},
          else: judge(test, known, facts)

      {test, Map.put(judged, :covered, known.covered)}
    end)
  end

  defp judge(test, known, facts) do
    {marks, gone} = standing(Index.marks(known, facts.rules), facts)

    case how(test, marks, facts) do
      :unknown -> new_rules(%{how: other_rules(test, known, facts), gone: gone}, known, facts)
      :older -> %{how: :older, gone: gone}
      how -> %{how: how}
    end
  end

  defp new_rules(judged, known, facts) do
    if Map.keys(known.whole) -- [facts.rules] == [],
      do: judged,
      else: Map.merge(judged, %{new_rules: true})
  end

  # The marks whose source files are all there, and the files the others miss.
  defp standing(marks, facts) do
    {lost, standing} =
      Enum.split_with(marks, fn {_hash, mark} -> Enum.any?(mark.sources, facts.gone?) end)

    gone = for {_hash, mark} <- lost, source <- mark.sources, facts.gone?.(source), do: source
    {Map.new(standing), gone |> Enum.uniq() |> Enum.sort()}
  end

  defp how(_test, marks, _facts) when marks == %{}, do: :unknown

  defp how(test, marks, facts) do
    case Map.fetch(marks, facts.base.(test)) do
      {:ok, %{tests: :every_test}} -> :known
      {:ok, %{tests: :some_tests}} -> :excluded
      :error -> if Map.keys(marks) == [facts.now.(test)], do: :unknown, else: :older
    end
  end

  # A branch that changes the rules cannot have an index built under them on its base, so
  # one that knows the base's content under the old ones is as good as it gets.
  defp other_rules(test, known, %{rules_changed?: true} = facts) do
    marks =
      known.whole |> Map.keys() |> Enum.map(&elem(standing(Index.marks(known, &1), facts), 0))

    if Enum.any?(marks, &(how(test, &1, facts) in [:known, :excluded])),
      do: :older,
      else: :unknown
  end

  defp other_rules(_test, _known, _facts), do: :unknown

  @doc """
  The file plans (`t:Juggernaut.Plan.file_plan/0`) of the code the test files `tests`
  cover, by the `knowledge` the index has of them (`knowledge/4`). `keep?` says whether a
  source file can be mutated (under `paths`, not excluded, present).
  """
  @spec files(
          [String.t()],
          Config.t(),
          [String.t()],
          %{String.t() => knowledge()},
          (String.t() -> boolean())
        ) :: [%{path: String.t(), lines: :all | MapSet.t(pos_integer())}]
  def files(tests, config, test_paths, knowledge, keep?) do
    tests
    |> Enum.flat_map(&covered(&1, Map.fetch!(knowledge, &1), config, test_paths))
    |> Enum.filter(fn {source, _functions} -> keep?.(source) end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.flat_map(fn {source, functions} -> plan(config.root, source, functions) end)
  end

  @doc """
  The test files among `tests` that are not `:known` (`knowledge/4`), each with the
  conventional source files it is followed by (`files/5` plans them whole): those `keep?`
  keeps, in the order of `paths`, or none (HOL-299); one that is `:excluded` says so, and
  one whose source files are `gone` names them, and one probed under other rules has
  `new_rules`.
  """
  @spec followed_by_name(
          [String.t()],
          Config.t(),
          [String.t()],
          %{String.t() => knowledge()},
          (String.t() -> boolean())
        ) :: [Run.followed()]
  def followed_by_name(tests, config, test_paths, knowledge, keep?) do
    for test <- tests, known = Map.fetch!(knowledge, test), known.how != :known do
      sources = Enum.filter(conventional(test, config.paths, test_paths), keep?)
      followed(%{test: test, sources: sources}, known)
    end
  end

  defp followed(followed, %{how: :excluded}), do: Map.merge(followed, %{excluded: true})

  defp followed(followed, known) do
    why = known |> Map.take([:gone, :new_rules]) |> Map.reject(&(&1 == {:gone, []}))
    Map.merge(followed, why)
  end

  # `{source, functions}` pairs: `:all`, or a list of function keys.
  defp covered(test, %{how: how, covered: covered}, config, test_paths) do
    by_name = if how == :known, do: [], else: conventional(test, config.paths, test_paths)
    # juggernaut:ignore[operand_swap] order only: files/5 groups the pairs by path
    Map.to_list(covered) ++ Enum.map(by_name, &{&1, :all})
  end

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
