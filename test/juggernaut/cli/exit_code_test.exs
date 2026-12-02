defmodule Juggernaut.CLI.ExitCodeTest do
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.CLI.ExitCode
  alias Juggernaut.Error

  describe "of/1" do
    test "maps each outcome to its documented code" do
      assert ExitCode.of(:ok) == 0
      assert ExitCode.of(:gate_failed) == 1
      assert ExitCode.of(%Error{type: :usage, message: "x"}) == 2
      assert ExitCode.of(%Error{type: :config, message: "x"}) == 2
      assert ExitCode.of(%Error{type: :infrastructure, message: "x"}) == 3
    end
  end

  describe "combine/1" do
    test "usage beats infrastructure beats gate failure beats pass" do
      assert ExitCode.combine([0, 1, 3, 2]) == 2
      assert ExitCode.combine([1, 3, 0]) == 3
      assert ExitCode.combine([0, 1]) == 1
      assert ExitCode.combine([0, 0]) == 0
    end

    test "no outcomes is a pass" do
      assert ExitCode.combine([]) == 0
    end

    test "rejects a code outside 0..3" do
      assert_raise FunctionClauseError, fn -> ExitCode.combine([4]) end
    end
  end

  describe "halt/1" do
    test "returns :ok for 0 and exits with a shutdown code otherwise" do
      assert ExitCode.halt(0) == :ok
      assert catch_exit(ExitCode.halt(1)) == {:shutdown, 1}
      assert catch_exit(ExitCode.halt(2)) == {:shutdown, 2}
      assert catch_exit(ExitCode.halt(3)) == {:shutdown, 3}
    end

    test "takes no code outside 0 to 3" do
      assert_raise FunctionClauseError, fn -> ExitCode.halt(-1) end
      assert_raise FunctionClauseError, fn -> ExitCode.halt(4) end
    end
  end
end
