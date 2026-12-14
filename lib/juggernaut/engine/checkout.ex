defmodule Juggernaut.Engine.Checkout do
  @moduledoc """
  What a run records about the checkout it ran in (design notes §7.2): the commit, whether
  the tree was dirty, and a hash of the dirt.

  Only the run's inputs count (the pathspecs given: a run passes its `paths`, test paths,
  `config`, `priv`, `mix.exs`, `mix.lock`, `.juggernaut.exs` and the triage file:
  `Juggernaut.Engine.Reuse.checkout_inputs/2`), so a
  notes file or a log directory beside the project never makes a run dirty.
  `dirty_hash` is the SHA-256 of `git diff HEAD` plus the path and contents of each
  untracked file there, so two runs on the same uncommitted work share it. Without git
  (or outside a repository) everything is `nil` and the tree counts as clean: the run
  still happens, it only records less.
  """

  alias Juggernaut.Plan.Git

  @type t :: %{commit: String.t() | nil, dirty?: boolean(), dirty_hash: String.t() | nil}

  @doc """
  The checkout facts of the project at `root` for the pathspecs `specs` (default the
  whole project), with git run through `git` (by default `quiet/2`: a project outside a
  repository is normal here, and git's message about it is not shown).
  """
  @spec read(Path.t(), Git.runner(), [String.t()]) :: t()
  def read(root, git \\ &quiet/2, specs \\ ["."]) do
    with {:ok, head} <- git.(["rev-parse", "--short=7", "HEAD"], root),
         {:ok, status} <- git.(["status", "--porcelain", "--" | specs], root) do
      commit = String.trim(head)

      if String.trim(status) == "",
        do: %{commit: commit, dirty?: false, dirty_hash: nil},
        else: %{commit: commit, dirty?: true, dirty_hash: dirty_hash(root, git, specs)}
    else
      {:error, _reason} -> %{commit: nil, dirty?: false, dirty_hash: nil}
    end
  end

  defp dirty_hash(root, git, specs) do
    diff = ok_or_empty(git.(["diff", "HEAD", "--" | specs], root))

    untracked =
      ["ls-files", "-z", "--others", "--exclude-standard", "--" | specs]
      |> git.(root)
      |> ok_or_empty()
      |> String.split(<<0>>, trim: true)
      |> Enum.sort()
      |> Enum.map(&[&1, 0, read_file(root, &1)])

    :sha256 |> :crypto.hash([diff | untracked]) |> Base.encode16(case: :lower)
  end

  @doc """
  Runs git with `args` in `root`, its stderr merged into the output. `env` changes its
  environment, as `System.cmd/3` takes it (`nil` unsets a variable).
  """
  @spec quiet([String.t()], Path.t(), [{String.t(), String.t() | nil}]) ::
          {:ok, String.t()} | {:error, String.t()}
  def quiet(args, root, env \\ []) do
    case System.find_executable("git") do
      nil -> {:error, "git is not installed"}
      git -> run(git, args, cd: root, env: env, stderr_to_stdout: true)
    end
  end

  defp run(git, args, opts) do
    case System.cmd(git, args, opts) do
      {out, 0} -> {:ok, out}
      {out, _status} -> {:error, String.trim(out)}
    end
  end

  defp ok_or_empty({:ok, out}), do: out
  defp ok_or_empty({:error, _reason}), do: ""

  defp read_file(root, path) do
    case File.read(Path.join(root, path)) do
      {:ok, contents} -> contents
      {:error, _reason} -> ""
    end
  end
end
