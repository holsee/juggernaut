defmodule Mix.Tasks.Juggernaut.Install.Refused do
  @moduledoc false
  # Queued by `mix juggernaut.install --agents` when another task runs it (as
  # `mix igniter.install juggernaut --agents` does), which does not call its run/1: after
  # Igniter has written the other files, it exits 2 when `AGENTS.md` is still refused.

  use Mix.Task

  @impl Mix.Task
  def run(_argv), do: Juggernaut.Install.halt_if_refused(File.cwd!(), Mix.shell())
end
