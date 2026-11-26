defmodule GenserverApp.Greeter do
  @moduledoc """
  A singleton that builds its greeting once, while the app starts, and caches it in
  `:persistent_term`: no test runs `build/1` again.
  """
  use GenServer

  @key {__MODULE__, :greeting}

  def start_link(_opts), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  def greeting, do: :persistent_term.get(@key)

  @impl GenServer
  def init(:ok) do
    :persistent_term.put(@key, build(Application.get_env(:genserver_app, :name, "world")))
    {:ok, nil}
  end

  defp build(name) when is_binary(name), do: "hello, " <> name
end
