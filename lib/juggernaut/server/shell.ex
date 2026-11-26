defmodule Juggernaut.Server.Shell do
  @moduledoc """
  The Mix shell while `mix juggernaut.server` runs: what a task prints with `Mix.shell/0`
  goes to the client whose job runs in the calling process (`sink/1`), so an attached run
  prints exactly what a standalone one does. Outside a job it is the shell that was in
  place when the server started (`install/0`), usually `Mix.Shell.IO`.
  """

  @behaviour Mix.Shell

  @key :juggernaut_server_sink
  @fallback {__MODULE__, :fallback}

  @doc "Makes this the Mix shell, keeping the current one for output outside jobs."
  @spec install() :: :ok
  def install do
    current = Mix.shell()
    if current != __MODULE__, do: :persistent_term.put(@fallback, current)
    Mix.shell(__MODULE__)
    :ok
  end

  @doc "Puts back the shell `install/0` found."
  @spec uninstall() :: :ok
  def uninstall do
    if Mix.shell() == __MODULE__, do: Mix.shell(fallback())
    :ok
  end

  defp fallback, do: :persistent_term.get(@fallback, Mix.Shell.IO)

  @doc "Sends what this process prints through the shell to `pid` as `{:out, device, text}`."
  @spec sink(pid() | nil) :: term()
  def sink(pid), do: Process.put(@key, pid)

  @impl Mix.Shell
  def info(message), do: out(:stdout, message, :info)

  @impl Mix.Shell
  def error(message), do: out(:stderr, message, :error)

  @impl Mix.Shell
  def print_app, do: :ok

  @impl Mix.Shell
  def prompt(message), do: fallback().prompt(message)

  @impl Mix.Shell
  def yes?(message, opts \\ []), do: fallback().yes?(message, opts)

  @impl Mix.Shell
  def cmd(command, opts \\ []), do: fallback().cmd(command, opts)

  defp out(device, message, fun) do
    case Process.get(@key) do
      nil ->
        apply(fallback(), fun, [message])

      pid ->
        send(pid, {:out, device, IO.chardata_to_string(IO.ANSI.format(message, false)) <> "\n"})
    end

    :ok
  end
end
