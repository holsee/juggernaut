defmodule EctoApp.SharedItemsTest do
  # Not async: the owner shares its connection, as a test that starts processes needs.
  use EctoApp.DataCase

  alias EctoApp.Items

  test "a process the test starts sees the test's rows" do
    Items.create("gear", 2)
    task = Task.async(fn -> Items.total() end)
    assert Task.await(task) == 2
  end
end
