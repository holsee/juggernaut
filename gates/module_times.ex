defmodule Juggernaut.Gates.ModuleTimes do
  @moduledoc """
  An ExUnit formatter that records how long each test module took, from its start to
  its end (its `setup_all` included, which `--slowest-modules` leaves out), and writes
  them to the file named by `JUGGERNAUT_MODULE_TIMES` when the suite finishes: one
  `ms<TAB>file` line per module, slowest first. `mix gates.test` reads them to report
  each partition and to refresh the weights it splits the integration modules by.
  """

  use GenServer

  @impl GenServer
  def init(_opts), do: {:ok, %{started: %{}, times: []}}

  @impl GenServer
  def handle_cast({:module_started, %ExUnit.TestModule{name: name}}, state),
    do: {:noreply, put_in(state.started[name], now())}

  def handle_cast({:module_finished, %ExUnit.TestModule{name: name, file: file}}, state) do
    {started, rest} = Map.pop(state.started, name, now())
    file = Path.relative_to_cwd(file)
    {:noreply, %{state | started: rest, times: [{now() - started, file} | state.times]}}
  end

  def handle_cast({:suite_finished, _times}, state) do
    with path when is_binary(path) <- System.get_env("JUGGERNAUT_MODULE_TIMES") do
      lines = for {ms, file} <- Enum.sort(state.times, :desc), do: "#{ms}\t#{file}\n"
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, lines)
    end

    {:noreply, state}
  end

  def handle_cast(_event, state), do: {:noreply, state}

  defp now, do: System.monotonic_time(:millisecond)
end
