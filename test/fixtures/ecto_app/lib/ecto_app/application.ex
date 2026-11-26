defmodule EctoApp.Application do
  @moduledoc false
  use Application

  @impl Application
  def start(_type, _args) do
    Supervisor.start_link([EctoApp.Repo], strategy: :one_for_one, name: EctoApp.Supervisor)
  end
end
