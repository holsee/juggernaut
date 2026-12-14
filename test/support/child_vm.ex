defmodule Juggernaut.ChildVm do
  @moduledoc """
  A command started in an OS process of its own and ended by a signal, for the tests of
  what a stopped run leaves (`Juggernaut.CLI.Stop`). The test that starts it owns it: the
  process is killed when the test ends.
  """

  import ExUnit.Callbacks, only: [on_exit: 1]
  import ExUnit.Assertions, only: [flunk: 1]

  @type t :: %{port: port(), os_pid: non_neg_integer(), seen: String.t()}

  @doc "Runs `code` in an `elixir` VM in `dir`, with this VM's code paths and Mix started."
  @spec elixir(Path.t(), String.t()) :: t()
  def elixir(dir, code), do: start("elixir", args(code), cd: dir)

  @doc "As `elixir/2`, with a stdout that nobody reads; what it says on stderr is seen."
  @spec unread(Path.t(), String.t()) :: t()
  def unread(dir, code) do
    script = """
    mkfifo unread
    sleep 30 < unread > /dev/null 2>&1 &
    exec elixir "$@" > unread
    """

    start("sh", ["-c", script, "sh" | args(code)], cd: dir)
  end

  defp args(code) do
    paths = Enum.flat_map(:code.get_path(), &["-pa", List.to_string(&1)])
    paths ++ ["-e", "Mix.start()\nApplication.load(:juggernaut)\n" <> code]
  end

  @doc "Starts `command` with `args`; `opts` are more port options (`:cd`, `:env`)."
  @spec start(String.t(), [String.t()], keyword()) :: t()
  def start(command, args, opts) do
    base = [:binary, :exit_status, :stderr_to_stdout, args: args]
    port = Port.open({:spawn_executable, System.find_executable(command)}, base ++ opts)
    {:os_pid, os_pid} = Port.info(port, :os_pid)
    on_exit(fn -> System.cmd("kill", ["-KILL", "#{os_pid}"], stderr_to_stdout: true) end)
    %{port: port, os_pid: os_pid, seen: ""}
  end

  @doc "Waits until the process has printed `text` (stdout or stderr)."
  @spec until(t(), String.t()) :: t()
  def until(%{port: port} = vm, text) do
    if String.contains?(vm.seen, text) do
      vm
    else
      receive do
        {^port, {:data, data}} -> until(%{vm | seen: vm.seen <> data}, text)
        {^port, {:exit_status, status}} -> flunk("ended early (#{status}): #{vm.seen}")
      end
    end
  end

  @doc "Sends the process `signal` (`TERM`); returns its exit status and all its output."
  @spec stop(t(), String.t()) :: {non_neg_integer(), String.t()}
  def stop(vm, signal) do
    {_, 0} = System.cmd("kill", ["-#{signal}", "#{vm.os_pid}"])
    ended(vm.port, vm.seen)
  end

  defp ended(port, seen) do
    receive do
      {^port, {:data, data}} -> ended(port, seen <> data)
      {^port, {:exit_status, status}} -> {status, seen}
    end
  end

  @doc "The OS pids of every process under the process, its children's children included."
  @spec descendants(t()) :: [non_neg_integer()]
  def descendants(vm) do
    {out, 0} = System.cmd("ps", ["-eo", "pid=,ppid="])

    out
    |> String.split()
    |> Enum.map(&String.to_integer/1)
    |> Enum.chunk_every(2)
    |> Enum.group_by(&List.last/1, &hd/1)
    |> under(vm.os_pid)
  end

  defp under(children, pid),
    do: Enum.flat_map(Map.get(children, pid, []), &[&1 | under(children, &1)])
end
