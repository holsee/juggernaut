defmodule GenserverApp.Application do
  @moduledoc false
  use Application

  @impl Application
  def start(_type, _args) do
    limit = GenserverApp.Limits.limit(Application.get_env(:genserver_app, :limit))
    :persistent_term.put({GenserverApp.Limits, :limit}, limit)
    :persistent_term.put({GenserverApp.Limits, :window}, GenserverApp.Limits.window(30))

    children = [
      GenserverApp.Greeter,
      GenserverApp.Counter,
      {Registry, keys: :duplicate, name: GenserverApp.Bus},
      GenserverApp.Listener
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: GenserverApp.Supervisor)
  end
end
