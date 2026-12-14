defmodule Mix.Tasks.SignalDemo do
  @moduledoc """
  A task the stopped-run tests run through `Juggernaut.CLI.main/2` in a VM of its own
  (`test/juggernaut/cli/stop_vm_test.exs`). Its argument says what it does:

    * `done` - returns at once; `fail` - returns exit code 1;
    * `flood` - fills stdout, says `full` on stderr and blocks;
    * `wait` - prints `ready` and blocks until a signal ends the VM;
    * `lock` - takes the checkout lock, then waits;
    * `serve` - starts a `Juggernaut.Server` whose jobs are this task, prints `serving`
      and blocks.
  """

  @behaviour Juggernaut.CLI.Task

  alias Juggernaut.Server
  alias Juggernaut.Store
  alias Juggernaut.Store.Layout
  alias Juggernaut.Store.Lock

  @impl true
  def cli, do: [options: [output: [type: :string]], positional: {1, 1}]

  @impl true
  def execute(_opts, ["done"], _ctx), do: :ok
  def execute(_opts, ["fail"], _ctx), do: {:ok, 1}

  def execute(_opts, ["flood"], _ctx) do
    spawn_link(fn -> IO.write(String.duplicate("x", 5_000_000)) end)
    Process.sleep(500)
    IO.puts(:stderr, "full")
    Process.sleep(:infinity)
  end

  def execute(_opts, ["wait"], _ctx), do: block("ready")

  def execute(_opts, ["lock"], ctx) do
    store = Store.root(ctx.root)
    {:ok, _layout} = Layout.ensure(store)
    {:ok, _lock} = Lock.acquire(store, "stopped-run")
    block("ready")
  end

  def execute(_opts, ["serve"], ctx) do
    {:ok, _server} =
      Server.start(root: ctx.root, env: %{}, idle_timeout_ms: 0, tasks: %{"run" => __MODULE__})

    block("serving")
  end

  defp block(line) do
    Mix.shell().info(line)
    Process.sleep(:infinity)
  end
end
