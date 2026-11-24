defmodule Juggernaut.SnapshotApp do
  @moduledoc """
  The callback module of `:jg_snapshot_app`, an application the snapshot tests load and
  start at runtime so that a process can belong to it (an application without a callback
  module has no master, and so no processes of its own). It starts an empty supervisor.
  """
  use Application

  @app :jg_snapshot_app

  @impl Application
  def start(_type, _args), do: Supervisor.start_link([], strategy: :one_for_one)

  @doc "Loads and starts the application; returns its name."
  @spec start!() :: atom()
  def start! do
    spec = [
      description: ~c"snapshot test",
      vsn: ~c"0.1.0",
      modules: [__MODULE__],
      registered: [],
      mod: {__MODULE__, []}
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
