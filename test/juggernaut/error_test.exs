defmodule Juggernaut.ErrorTest do
  use ExUnit.Case, async: true

  alias Juggernaut.Error

  test "builds each error type with a message and details" do
    assert %Error{type: :usage, message: "bad", details: %{flag: "--x"}} =
             Error.usage("bad", %{flag: "--x"})

    assert %Error{type: :config, message: "bad", details: %{}} = Error.config("bad")

    assert %Error{type: :infrastructure, message: "down", details: %{}} =
             Error.infrastructure("down")
  end

  test "is an exception whose message is its message" do
    error = Error.config("invalid")
    assert Exception.message(error) == "invalid"
    assert_raise Error, "invalid", fn -> raise error end
  end

  test "an unavailable task is a usage error naming the task and the slice" do
    error = Error.unavailable("mix juggernaut.explain", "V2")
    assert error.type == :usage
    assert error.message == "mix juggernaut.explain is not yet available (slice V2)"
    assert error.details == %{task: "mix juggernaut.explain", slice: "V2"}
  end

  test "to_map/1 gives the agent error object with string keys" do
    map = Error.to_map(Error.config("nope", %{file: ".juggernaut.exs"}))
    assert map == %{"type" => "config", "message" => "nope", "file" => ".juggernaut.exs"}
  end
end
