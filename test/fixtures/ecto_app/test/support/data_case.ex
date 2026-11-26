defmodule EctoApp.DataCase do
  @moduledoc "Each test owns a sandboxed connection (shared unless the test is async)."
  use ExUnit.CaseTemplate

  alias Ecto.Adapters.SQL.Sandbox

  setup tags do
    pid = Sandbox.start_owner!(EctoApp.Repo, shared: not tags[:async])
    on_exit(fn -> Sandbox.stop_owner(pid) end)
    :ok
  end
end
