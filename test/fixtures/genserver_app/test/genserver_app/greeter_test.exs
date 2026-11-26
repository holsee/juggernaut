defmodule GenserverApp.GreeterTest do
  use ExUnit.Case, async: true

  test "the greeting is built at boot" do
    assert GenserverApp.Greeter.greeting() == "hello, world"
  end
end
