defmodule Juggernaut.Plan.Git do
  @moduledoc """
  The git queries the planner needs, run in the project root through a runner function
  (`run/2` by default; tests pass their own). Paths are relative to the project root
  (`--relative`), so a project in a subdirectory of its repository works.

  Every failure is a usage error (exit 2): git missing, not a repository, or a ref that
  does not resolve. Nothing falls back silently to another scope.
  """

  alias Juggernaut.Error

  @type runner :: ([String.t()], Path.t() -> {:ok, String.t()} | {:error, String.t()})

  @doc """
  Runs git with `args` in `root`. Success returns stdout alone: git writes warnings (such
  as core.autocrlf's "LF will be replaced by CRLF") to stderr, and merged into stdout they
  would corrupt the `-z` path listings, so they pass through to the terminal instead. On
  failure git runs again with stderr captured, for its message.
  """
  @spec run([String.t()], Path.t()) :: {:ok, String.t()} | {:error, String.t()}
  def run(args, root) do
    case System.find_executable("git") do
      nil -> {:error, "git is not installed"}
      git -> run(git, args, root)
    end
  end

  defp run(git, args, root) do
    case System.cmd(git, args, cd: root) do
      {out, 0} -> {:ok, out}
      {_out, _status} -> {:error, failure(git, args, root)}
    end
  end

  defp failure(git, args, root) do
    {out, _status} = System.cmd(git, args, cd: root, stderr_to_stdout: true)
    String.trim(out)
  end

  @doc """
  The merge base of `ref` and `HEAD`. Git says nothing when they share no commit, as in a
  shallow clone, so that reason is given here (HOL-178).
  """
  @spec merge_base(runner(), Path.t(), String.t()) :: {:ok, String.t()} | {:error, Error.t()}
  def merge_base(runner, root, ref) do
    runner = fn args, dir ->
      case runner.(args, dir) do
        {:error, ""} ->
          {:error,
           "no common commit: is this a shallow clone? Fetch the history with git fetch " <>
             "--unshallow, or fetch-depth: 0 in actions/checkout"}

        result ->
          result
      end
    end

    with {:ok, out} <-
           git(
             runner,
             root,
             ["merge-base", ref, "HEAD"],
             "cannot find the merge base of #{ref} and HEAD"
           ) do
      {:ok, String.trim(out)}
    end
  end

  @doc "Files changed since `base` (committed or not), relative to `root`."
  @spec changed_files(runner(), Path.t(), String.t()) :: {:ok, [String.t()]} | {:error, Error.t()}
  def changed_files(runner, root, base) do
    with {:ok, out} <-
           git(
             runner,
             root,
             ["diff", "--name-only", "-z", "--relative", "--no-renames", base],
             "cannot diff against #{base}"
           ) do
      {:ok, lines(out)}
    end
  end

  @doc """
  Of the files changed since `base` (committed or not), relative to `root`: those `added`
  since it (a rename's or a copy's new path included), and the old path of each rename by
  its new path (`renamed`), so a test that existed at the base is told from a new one
  (HOL-299).
  """
  @spec changes(runner(), Path.t(), String.t()) ::
          {:ok, %{added: MapSet.t(String.t()), renamed: %{String.t() => String.t()}}}
          | {:error, Error.t()}
  def changes(runner, root, base) do
    with {:ok, out} <-
           git(
             runner,
             root,
             ["diff", "--name-status", "-z", "--relative", "-M", base],
             "cannot diff against #{base}"
           ) do
      {:ok, out |> lines() |> statuses([], [])}
    end
  end

  # `--name-status -z`: a status, then its path, or for a rename or a copy (`R` or `C` and
  # a score) its old and new paths.
  defp statuses([<<?R, _score::binary>>, old, new | rest], added, renamed),
    do: statuses(rest, [new | added], [{new, old} | renamed])

  defp statuses([<<?C, _score::binary>>, _source, new | rest], added, renamed),
    do: statuses(rest, [new | added], renamed)

  defp statuses(["A", path | rest], added, renamed),
    do: statuses(rest, [path | added], renamed)

  defp statuses([_status, _path | rest], added, renamed), do: statuses(rest, added, renamed)
  defp statuses([], added, renamed), do: %{added: MapSet.new(added), renamed: Map.new(renamed)}

  @doc """
  The content of `path` (relative to `root`) at `base` as a checkout would write it: its
  line endings converted and its filters run, so it compares with the file on disk.
  """
  @spec content(runner(), Path.t(), String.t(), String.t()) ::
          {:ok, binary()} | {:error, Error.t()}
  def content(runner, root, base, path) do
    git(
      runner,
      root,
      ["cat-file", "--filters", "#{base}:./#{path}"],
      "cannot read #{path} at #{base}"
    )
  end

  @doc """
  Whether `path` (relative to `root`) was at `base`. Unlike `content/4` of a path that was
  not, it is no failure, which git would tell the user of.
  """
  @spec at?(runner(), Path.t(), String.t(), String.t()) :: {:ok, boolean()} | {:error, Error.t()}
  def at?(runner, root, base, path) do
    with {:ok, out} <-
           git(
             runner,
             root,
             ["ls-tree", "--name-only", "-z", base, "--", path],
             "cannot look for #{path} at #{base}"
           ) do
      {:ok, path in lines(out)}
    end
  end

  @doc "Untracked, not ignored files, relative to `root`."
  @spec untracked(runner(), Path.t()) :: {:ok, [String.t()]} | {:error, Error.t()}
  def untracked(runner, root) do
    with {:ok, out} <-
           git(
             runner,
             root,
             ["ls-files", "-z", "--others", "--exclude-standard"],
             "cannot list untracked files"
           ) do
      {:ok, lines(out)}
    end
  end

  @doc "The `-U0` diff of the working tree against `base` for `paths`."
  @spec diff(runner(), Path.t(), String.t(), [String.t()]) ::
          {:ok, String.t()} | {:error, Error.t()}
  def diff(runner, root, base, paths) do
    args = [
      "diff",
      "-U0",
      "--no-color",
      "--no-ext-diff",
      "--no-renames",
      "--relative",
      # The headers must read `+++ b/<path>` whatever diff.noprefix, diff.mnemonicPrefix
      # or diff.srcPrefix/dstPrefix say, or Hunks would find no files.
      "--src-prefix=a/",
      "--dst-prefix=b/",
      base,
      "--" | paths
    ]

    git(runner, root, args, "cannot diff against #{base}")
  end

  @hint " (name files with --files to run without git)"

  defp git(runner, root, args, what) do
    case runner.(args, root) do
      {:ok, out} ->
        {:ok, out}

      {:error, reason} ->
        {:error, Error.usage("#{what}: #{reason}" <> @hint, %{git: Enum.join(args, " ")})}
    end
  end

  @doc false
  # A failure's message without the hint for a run that git stops (a comparison a run
  # can do without, `Juggernaut.Ignore.Added`, is not one).
  @spec without_hint(String.t()) :: String.t()
  def without_hint(message), do: String.replace_suffix(message, @hint, "")

  # `-z` output: NUL-separated paths, never quoted (core.quotePath does not apply).
  defp lines(out), do: String.split(out, <<0>>, trim: true)
end
