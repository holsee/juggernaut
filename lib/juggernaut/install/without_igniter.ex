defmodule Juggernaut.Install.WithoutIgniter do
  @moduledoc """
  `mix juggernaut.install` when Igniter is not available. `--agents` alone writes the agent
  guidance (`Juggernaut.Install.write_agents/1`) and prints each file with what changed;
  anything else prints how to install Igniter and exits 2.

  The task's Igniter-less version delegates here. This module is always compiled, so it is
  tested in a build that has Igniter, where the task itself is the Igniter version.
  """

  alias Juggernaut.CLI.ExitCode
  alias Juggernaut.Install

  @doc "Runs the task for `argv` in the project at `root`, printing through `shell`."
  @spec run([String.t()], Path.t(), module()) :: :ok | no_return()
  def run(argv, root \\ File.cwd!(), shell \\ Mix.shell())

  def run(["--agents"], root, shell) do
    for {path, change} <- Install.write_agents(root), do: shell.info("#{path}: #{change}")
    :ok
  end

  def run(_argv, _root, shell) do
    shell.error(Install.igniter_missing_message())
    ExitCode.halt(2)
  end
end
