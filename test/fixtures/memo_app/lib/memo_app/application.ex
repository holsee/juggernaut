defmodule MemoApp.Application do
  @moduledoc false
  use Application

  @impl Application
  def start(_type, _args) do
    children = [MemoApp.Table, MemoApp.Cache]
    Supervisor.start_link(children, strategy: :one_for_one, name: MemoApp.Supervisor)
  end
end
