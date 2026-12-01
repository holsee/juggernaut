defmodule Juggernaut.FailuresTest do
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Failures

  defp failing(name, failure), do: %{id: {A, name}, state: :failed, failure: failure}

  test "details/1 gives each failure's message, and the test's own output when it wrote any" do
    outcomes = [
      failing(:"test a", %{
        message: "** (RuntimeError) boom",
        output: "fatal: not a git repository\n"
      }),
      failing(:"test b", %{message: "** (RuntimeError) quiet", output: nil}),
      failing(:"test c", %{message: "** (RuntimeError) old outcome"})
    ]

    assert Failures.details(outcomes) == %{
             tests: [~s({A, :"test a"}), ~s({A, :"test b"}), ~s({A, :"test c"})],
             failures: [
               %{
                 test: ~s({A, :"test a"}),
                 message: "** (RuntimeError) boom",
                 output: "fatal: not a git repository\n"
               },
               %{test: ~s({A, :"test b"}), message: "** (RuntimeError) quiet"},
               %{test: ~s({A, :"test c"}), message: "** (RuntimeError) old outcome"}
             ]
           }
  end

  test "first/1 adds the first line of the test's own output after its message" do
    outcomes = [
      failing(:"test a", %{message: "boom", output: "\nfatal: not a git repository\nx\n"})
    ]

    assert Failures.first(outcomes) ==
             ~s(; first failure, {A, :"test a"}: boom; it wrote: fatal: not a git repository)
  end
end
