defmodule Juggernaut.Coverage.Selection do
  @moduledoc """
  Which tests a mutant runs, from the probe's labels (design notes §10.5).

  A mutant's labels are those of every hit on its site, across every probed test file
  (`Juggernaut.Peer.Recorder`, with the controller's `{:file, file}` for a job's own
  hits). The selection, first rule that applies:

    1. `:boot` - the site ran while the app started or the tests loaded: the boot lane
       (§10.8), whatever else hit it, since no job runs that code again. Its `warm` key
       holds the selection the labels give by the rules below, for the tests that run
       the code again after boot: the mutant is tried with them on a warm worker first;
    2. `:suite` - a hit no test or test file owns (a cast, a timer, a message, a call
       from a process no test owns): the whole suite, with the reasons;
    3. `:file` - a hit owed to a test file but no single test (`setup_all`, `on_exit`,
       a process they started): every test of those files, plus the tests that hit it;
    4. `:tests` - the tests that hit it;
    5. `:none` - nothing hit it: `no_coverage`, no job.

  A `:suite` or `:file` selection also keeps `hits`: the tests that hit the site
  themselves, sorted. They are the likeliest killers, so `Juggernaut.Runner.Schedule`
  runs them first (D2).

  Test ids are `{module, name}`. Labels kept in the coverage index name them by strings
  (`Juggernaut.Coverage.Index`); `select/3` takes either.
  """

  @type id :: {module(), atom()}
  @type label ::
          {:test, id() | {String.t(), String.t()}}
          | {:file, String.t()}
          | {:none, {atom(), String.t()}}
  @type t :: %{
          optional(:warm) => t(),
          optional(:hits) => [id()],
          selection: :boot | :suite | :file | :tests | :none,
          tests: [id()] | :all,
          reason: String.t() | nil
        }

  @shown_reasons 3

  @doc """
  The selection of a mutant whose site has `labels` (`boot?` when it is in the boot
  set), given `inventory`: each test file's runnable tests, `%{file => [id]}`. A label
  for a test not in the inventory is dropped (the test is gone or excluded).
  """
  @spec select([label()], boolean(), %{String.t() => [id()]}) :: t()
  def select(labels, true, inventory),
    do: %{
      selection: :boot,
      tests: :all,
      reason: "it runs while the app starts or the tests load",
      warm: select(labels, false, inventory)
    }

  def select(labels, false, inventory) do
    grouped = Enum.group_by(labels, &elem(&1, 0), &elem(&1, 1))
    known = known_tests(inventory)
    tests = grouped |> Map.get(:test, []) |> Enum.flat_map(&List.wrap(Map.get(known, &1)))

    pick(
      Enum.uniq(Map.get(grouped, :none, [])),
      Enum.uniq(Map.get(grouped, :file, [])),
      Enum.uniq(tests),
      inventory
    )
  end

  defp pick([_ | _] = reasons, _files, tests, _inventory),
    do: %{selection: :suite, tests: :all, hits: Enum.sort(tests), reason: suite_reason(reasons)}

  defp pick([], [_ | _] = files, tests, inventory) do
    in_files = files |> Enum.flat_map(&Map.get(inventory, &1, [])) |> Enum.uniq()
    in_set = MapSet.new(in_files)
    others = tests |> Enum.uniq() |> Enum.reject(&MapSet.member?(in_set, &1))

    %{
      selection: :file,
      tests: Enum.sort(in_files ++ others),
      hits: Enum.sort(tests),
      reason:
        "it runs outside any single test in #{Enum.join(Enum.sort(files), ", ")} " <>
          "(setup_all, on_exit or a process they started): all #{length(in_files)} " <>
          "tests of #{plural(files, "that file", "those files")} run" <>
          others_reason(others, inventory)
    }
  end

  defp pick([], [], [_ | _] = tests, _inventory),
    do: %{selection: :tests, tests: Enum.sort(tests), reason: nil}

  defp pick([], [], [], _inventory),
    do: %{selection: :none, tests: [], reason: "no test runs it"}

  # The tests of other files that hit the site too, which a `file` selection also runs.
  defp others_reason([], _inventory), do: ""

  defp others_reason(others, inventory) do
    others_set = MapSet.new(others)

    files =
      for {file, ids} <- inventory, Enum.any?(ids, &MapSet.member?(others_set, &1)), do: file

    ", with #{length(others)} #{plural(others, "test", "tests")} of #{length(files)} " <>
      "other #{plural(files, "file", "files")} that #{plural(others, "runs", "run")} it"
  end

  defp plural([_one], one, _many), do: one
  defp plural(_list, _one, many), do: many

  # Each inventory id under itself and under its string form.
  defp known_tests(inventory) do
    for {_file, ids} <- inventory, id <- ids, key <- [id, string_id(id)], into: %{}, do: {key, id}
  end

  @doc "A test id as the coverage index keeps it: `{module, name}` as strings."
  @spec string_id(id()) :: {String.t(), String.t()}
  def string_id({module, name}), do: {Atom.to_string(module), Atom.to_string(name)}

  defp suite_reason(reasons) do
    {shown, rest} = reasons |> Enum.sort() |> Enum.split(@shown_reasons)
    more = if rest == [], do: "", else: " and #{length(rest)} more"
    "it runs outside any test: " <> Enum.map_join(shown, "; ", &describe/1) <> more
  end

  @doc "A readable form of an unattributed hit's reason."
  @spec describe({atom(), String.t()}) :: String.t()
  def describe({:call, who}), do: "a call to #{who} from a process no test owns"
  def describe({:cast, who}), do: "a cast to #{who}"
  def describe({:info, who}), do: "a message to #{who} (a timer, a broadcast or another)"
  def describe({:process, who}), do: "in #{who}, a process no test owns"
end
