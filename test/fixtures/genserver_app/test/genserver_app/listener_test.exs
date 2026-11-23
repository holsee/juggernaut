defmodule GenserverApp.ListenerTest do
  use ExUnit.Case, async: false

  alias GenserverApp.Listener

  test "a broadcast reaches the listener" do
    before = Listener.total()
    Listener.broadcast(2)
    # The broadcast's message was sent from this process, so it is handled before the call.
    assert Listener.total() == before + 2
  end
end
