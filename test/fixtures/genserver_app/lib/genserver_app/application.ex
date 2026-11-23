defmodule GenserverApp.Application do
  @moduledoc false
  use Application

  @impl Application
  def start(_type, _args) do
    children = [
      GenserverApp.Greeter,
      GenserverApp.Counter,
      {Registry, keys: :duplicate, name: GenserverApp.Bus},
      GenserverApp.Listener
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: GenserverApp.Supervisor)
  end
end
