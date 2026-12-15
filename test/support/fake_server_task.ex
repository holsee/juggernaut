defmodule Juggernaut.FakeServerTask do
  @moduledoc """
  A task a `Juggernaut.Server` runs for its tests in place of `mix juggernaut` and
  `mix juggernaut.check` (its `:tasks` option, HOL-149). Its positional arguments say
  what the job does; it tells the test process, whose pid the client sends as
  `JUGGERNAUT_TEST_PID`, `{:job, pid, args}` as it starts:

    * `say OUT ERR` - prints `OUT` through the Mix shell and `ERR` as progress;
    * `exit N` - ends with exit code `N`;
    * `wait` - waits for `:go`;
    * `crash` - exits the job's process abnormally; `crash call` as a call that timed out;
    * `pool` - asks the server for its pool with a request over the project's config
      and the job's `worker_opts`, and sends the test `{:pool, answer}`;
    * `ctx` - sends the test `{:ctx, ctx}`, without its functions.
    * `tell` - calls `ctx.index_told`, as a run does once it warned of a moved index;
    * `linked-crash RUN_ID` - marks the run `RUN_ID` started (`Juggernaut.Store.Unfinished`)
      and dies of a linked process's crash, which no catch in the job sees.
  """

  @behaviour Juggernaut.CLI.Task

  alias Juggernaut.CLI
  alias Juggernaut.Config
  alias Juggernaut.Store
  alias Juggernaut.Store.Unfinished

  # `output` is the client's (`mix juggernaut --output`); this task writes nothing there. A
  # watch adds `--lane`.
  @cli [
    options: [
      format: CLI.format_option([:human, :agent, :json]),
      output: [type: :string],
      lane: [type: :string],
      dry_run: [type: :boolean]
    ],
    positional: {0, 3}
  ]

  @impl true
  def cli, do: @cli

  @doc "The client environment that names `pid` as the test process."
  def env(pid \\ self()),
    do: %{"JUGGERNAUT_TEST_PID" => pid |> :erlang.pid_to_list() |> to_string()}

  @impl true
  def execute(_opts, args, ctx) do
    test = ctx.env["JUGGERNAUT_TEST_PID"] |> String.to_charlist() |> :erlang.list_to_pid()
    send(test, {:job, self(), args})
    act(args, ctx, test)
  end

  defp act(["say", out, err], ctx, _test) do
    Mix.shell().info(out)
    ctx.progress.(err)
    :ok
  end

  defp act(["exit", code], _ctx, _test), do: {:ok, String.to_integer(code)}

  defp act(["wait"], _ctx, _test) do
    receive do
      :go -> :ok
    end
  end

  defp act(["crash"], _ctx, _test), do: exit(:crashed)

  defp act(["crash", "call"], _ctx, _test),
    do: exit({:timeout, {GenServer, :call, [:pool, :checkout, 5_000]}})

  defp act(["pool"], ctx, test) do
    {:ok, config} = Config.load(ctx.root, ctx.env)

    request = %{
      config: config,
      root: ctx.root,
      env: ctx.env,
      workers: nil,
      worker_opts: Map.get(ctx, :worker_opts, [])
    }

    send(test, {:pool, ctx.pool.(request)})
    :ok
  end

  defp act(["tell"], ctx, _test) do
    ctx.index_told.()
    :ok
  end

  defp act(["linked-crash", run_id], ctx, _test) do
    Unfinished.track(Store.root(ctx.root), run_id, fn ->
      spawn_link(fn -> exit(:boom) end)
      Process.sleep(:infinity)
    end)
  end

  defp act(["ctx"], ctx, test) do
    send(test, {:ctx, Map.drop(ctx, [:progress, :pool])})
    :ok
  end
end
