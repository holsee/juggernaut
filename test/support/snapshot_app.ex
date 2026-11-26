defmodule Juggernaut.SnapshotApp do
  @moduledoc """
  The callback module of `:jg_snapshot_app`, an application the snapshot tests load and
  start at runtime so that a process can belong to it (an application without a callback
  module has no master, and so no processes of its own). It starts an empty supervisor;
  started with `table: true`, its `start/2` also creates the public table
  `:jg_snapshot_start_table` holding `{:seed, 1}`, owned by the app's start process.
  """
  use Application

  @app :jg_snapshot_app

  @impl Application
  def start(_type, opts) do
    if Keyword.get(opts, :table, false) do
      :ets.new(:jg_snapshot_start_table, [:named_table, :public, :set])
      :ets.insert(:jg_snapshot_start_table, {:seed, 1})
    end

    Supervisor.start_link([], strategy: :one_for_one)
  end

  @doc "Loads and starts the application with `opts` (`table: true`); returns its name."
  @spec start!(keyword()) :: atom()
  def start!(opts \\ []) do
    spec = [
      description: ~c"snapshot test",
      vsn: ~c"0.1.0",
      modules: [__MODULE__],
      registered: [],
      mod: {__MODULE__, opts}
    ]

    :ok = :application.load({:application, @app, spec})
    :ok = :application.start(@app)
    @app
  end

  @doc "The application's top supervisor."
  @spec supervisor() :: pid()
  def supervisor do
    {pid, __MODULE__} =
      @app |> :application_controller.get_master() |> :application_master.get_child()

    pid
  end

  @doc "Stops and unloads the application."
  @spec stop() :: :ok
  def stop do
    _ = :application.stop(@app)
    _ = :application.unload(@app)
    :ok
  end
end
