defmodule Juggernaut.Install.WithoutIgniter do
  @moduledoc """
  `mix juggernaut.install` when Igniter is not available. `--agents` alone writes the agent
  guidance (`Juggernaut.Install.write_agents/1`) and prints each file with what changed,
  or, for an `AGENTS.md` section holding text it did not write, why it was left alone
  (then it exits 2); anything else prints how to install Igniter and exits 2.

  The task's Igniter-less version delegates here. This module is always compiled, so it is
  tested in a build that has Igniter, where the task itself is the Igniter version.
  """

  alias Juggernaut.CLI.ExitCode
  alias Juggernaut.Install

  @doc "Runs the task for `argv` in the project at `root`, printing through `shell`."
  @spec run([String.t()], Path.t(), module()) :: :ok | no_return()
  def run(argv, root \\ File.cwd!(), shell \\ Mix.shell())

  def run(["--agents"], root, shell) do
    refused =
      for {path, change} <- Install.write_agents(root),
          refused?(path, change, shell),
          do: path

    if refused == [], do: :ok, else: ExitCode.halt(2)
  end

  def run(_argv, _root, shell) do
    shell.error(Install.igniter_missing_message())
    ExitCode.halt(2)
  end

  # Prints what changed in `path`, or why it was left alone (then true).
  defp refused?(path, {:refused, refusal}, shell) do
    shell.error("#{path}: " <> Install.agents_refusal(refusal))
    true
  end

  defp refused?(path, change, shell) do
    shell.info("#{path}: #{change}")
    false
  end
end
