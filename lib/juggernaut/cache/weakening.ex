defmodule Juggernaut.Cache.Weakening do
  @moduledoc """
  Whether the tests were weakened since a cached result was recorded (`DESIGN.md` §7.3),
  from the patch of the test paths and `config/` between the entry's commit and the
  working tree (untracked files read as added lines).

  Findings, each naming its file:

    * `:assertions_deleted` - a test module lost more assertion lines (`assert*`,
      `refute*`) than it gained;
    * `:skip_tag` - an added `@tag`, `@moduletag` or `@describetag` with `skip`, or with
      one of the tags the test helper excludes;
    * `:exunit_configured` - `ExUnit.configure` or `ExUnit.start` added in a test module;
    * `:test_deleted` - a test module deleted;
    * `:support_changed` - any file that is not a test module (`*_test.exs`) changed: test
      support, the helper, fixtures, config, or a test module renamed to something that
      is not one (named by its new path);
    * `:binary` - a binary change (or an untracked file that cannot be read).

  A tag counts only as code at the start of a line, not quoted inside a test. Any finding
  invalidates every cached entry of that commit (`Juggernaut.Cache`), and every finding is
  surfaced in the run's summary. Ported from notbot's `Notbot.Gates.MutationCache`
  (`weakening_patch?/2`, same author), with assertion deletions added.
  """

  alias Juggernaut.Engine.Checkout

  @type kind ::
          :assertions_deleted
          | :skip_tag
          | :exunit_configured
          | :test_deleted
          | :support_changed
          | :binary
  @type finding :: %{
          kind: kind(),
          file: String.t(),
          detail: String.t() | nil,
          commit: String.t() | nil
        }

  @assertion ~r/^\s*(assert|refute)\w*\b/
  @exunit ~r/^\s*ExUnit\.(configure|start)\b/

  @doc """
  The findings of each commit in `commits` (each with its `commit`), and the commits git
  could not diff against (`failed`; their entries cannot be trusted either). Diffs
  `test_paths` and `config` with `git` (`Juggernaut.Engine.Checkout.quiet/2`).
  """
  @spec check(Path.t(), [String.t()], [String.t()], Juggernaut.Plan.Git.runner()) :: %{
          findings: [finding()],
          failed: [String.t()]
        }
  def check(root, commits, test_paths, git \\ &Checkout.quiet/2) do
    # git takes a path given twice once, and prints its output in path order.
    paths = ["config" | test_paths]
    excluded = excluded_tags(File.read(Path.join(root, "test/test_helper.exs")))

    commits
    |> Enum.uniq()
    |> Enum.reduce(%{findings: [], failed: []}, fn commit, acc ->
      case patch(root, commit, paths, git) do
        {:ok, patch} -> %{acc | findings: acc.findings ++ findings(patch, excluded, commit)}
        :error -> %{acc | failed: acc.failed ++ [commit]}
      end
    end)
  end

  defp patch(root, commit, paths, git) do
    with {:ok, diff} <- git.(["diff", "-U0", "--no-color", commit, "--" | paths], root),
         {:ok, listed} <-
           git.(["ls-files", "-z", "--others", "--exclude-standard", "--" | paths], root) do
      # `git ls-files` lists in path order.
      untracked = String.split(listed, <<0>>, trim: true)
      {:ok, diff <> Enum.map_join(untracked, &added_file(&1, File.read(Path.join(root, &1))))}
    else
      {:error, _reason} -> :error
    end
  end

  defp added_file(path, {:ok, text}) do
    lines = text |> String.split("\n") |> Enum.map_join("\n", &("+" <> &1))
    "\ndiff --git a/#{path} b/#{path}\n+++ b/#{path}\n#{lines}\n"
  end

  defp added_file(path, _unreadable),
    do: "\ndiff --git a/#{path} b/#{path}\nBinary files a/#{path} and b/#{path} differ\n"

  @doc """
  The tags excluded in a test helper's source, given as a `File.read/1` result: the
  atoms and keyword keys of every literal `exclude: [...]` list, in order. A test tagged
  with one does not run. An unreadable or unparsable helper excludes nothing.
  """
  @spec excluded_tags({:ok, String.t()} | {:error, term()}) :: [String.t()]
  def excluded_tags({:ok, helper}) do
    case Code.string_to_quoted(helper) do
      {:ok, ast} -> ast |> Macro.prewalk([], &excluded/2) |> elem(1)
      {:error, _reason} -> []
    end
  end

  def excluded_tags(_read), do: []

  defp excluded({:exclude, tags} = node, acc) when is_list(tags),
    do: {node, acc ++ Enum.flat_map(tags, &tag_name/1)}

  defp excluded(node, acc), do: {node, acc}

  defp tag_name(tag) when is_atom(tag), do: [Atom.to_string(tag)]
  defp tag_name({tag, _value}) when is_atom(tag), do: [Atom.to_string(tag)]
  defp tag_name(_other), do: []

  @doc "The findings of a unified diff (see the module doc); `excluded` are tag names."
  @spec findings(String.t(), [String.t()]) :: [finding()]
  def findings(patch, excluded), do: findings(patch, excluded, nil)

  defp findings(patch, excluded, commit) do
    skip = skip_regex(excluded)

    patch
    |> String.split("\n")
    |> Enum.reduce([], &file_line/2)
    |> Enum.reverse()
    |> Enum.flat_map(fn {file, lines} -> file_findings(file, lines, skip) end)
    |> Enum.map(&%{&1 | commit: commit})
  end

  # Groups the patch's lines (each file's in reverse, which no finding depends on) by the
  # file of their `diff --git` header.
  defp file_line("diff --git " <> paths, acc), do: [{target(paths), []} | acc]
  defp file_line(_line, []), do: []
  defp file_line(line, [{file, lines} | rest]), do: [{file, [line | lines]} | rest]

  # A quoted pair of names, or one holding " b/", is kept as git wrote it.
  defp target(paths) do
    case String.split(paths, " b/") do
      ["a/" <> from, to] -> if test_module?(from), do: to, else: from
      _other -> paths
    end
  end

  defp file_findings(file, lines, skip) do
    cond do
      Enum.any?(lines, &String.starts_with?(&1, "Binary files ")) ->
        [finding(:binary, file, nil)]

      not test_module?(file) ->
        [finding(:support_changed, file, nil)]

      Enum.any?(lines, &String.starts_with?(&1, "deleted file mode ")) ->
        [finding(:test_deleted, file, nil)]

      true ->
        test_findings(file, added(lines), removed(lines), skip)
    end
  end

  defp test_findings(file, added, removed, skip) do
    net =
      Enum.count(removed, &Regex.match?(@assertion, &1)) -
        Enum.count(added, &Regex.match?(@assertion, &1))

    [
      net > 0 && finding(:assertions_deleted, file, "#{net} assertions removed"),
      Enum.any?(added, &Regex.match?(skip, &1)) && finding(:skip_tag, file, nil),
      Enum.any?(added, &Regex.match?(@exunit, &1)) && finding(:exunit_configured, file, nil)
    ]
    |> Enum.filter(& &1)
  end

  # The `+++` and `---` headers come along; their `++ b/...` text matches no pattern.
  defp added(lines), do: for("+" <> line <- lines, do: line)
  defp removed(lines), do: for("-" <> line <- lines, do: line)

  defp skip_regex(excluded) do
    tags = Enum.map_join(["skip" | excluded], "|", &Regex.escape/1)
    Regex.compile!("^\\s*@(module|describe)?tag\\b.*\\b(#{tags})\\b")
  end

  defp test_module?(path), do: String.ends_with?(path, "_test.exs")

  defp finding(kind, file, detail), do: %{kind: kind, file: file, detail: detail, commit: nil}
end
