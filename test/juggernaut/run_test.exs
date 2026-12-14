defmodule Juggernaut.RunTest do
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Mutant
  alias Juggernaut.Result
  alias Juggernaut.Run

  describe "new/1" do
    test "records versions, the actor, a truncated start time and a sortable id" do
      run =
        Run.new(
          lane: :gate,
          scope: %{kind: :full, ref: nil, files: []},
          started_at: ~U[2026-11-23 15:01:02.123456Z],
          env: %{"JUGGERNAUT_ACTOR" => "  holsee \n"}
        )

      assert run.format == 1
      assert Run.format() == run.format
      assert run.version == Juggernaut.version()
      assert run.elixir == System.version()
      assert run.otp == System.otp_release()
      assert run.actor == "holsee"
      assert run.started_at == ~U[2026-11-23 15:01:02.123Z]
      assert run.id =~ ~r/\A20261123T150102Z-[0-9a-f]{4}\z/
      assert run.mutants == []
      assert run.results == %{}
    end

    test "a given id and other fields are kept" do
      run =
        Run.new(
          lane: :inner,
          scope: %{kind: :since, ref: "main", files: []},
          id: "x",
          seed: 7,
          env: %{}
        )

      assert run.id == "x"
      assert run.seed == 7
      assert run.actor == nil
    end

    test "requires a lane and a scope" do
      assert_raise ArgumentError, fn -> Run.new(env: %{}) end
    end
  end

  test "new_id/2 is the UTC second and the random bytes in hex" do
    at = DateTime.new!(~D[2026-01-02], ~T[03:04:05], "Etc/UTC")
    assert Run.new_id(at, <<0x7F, 0x3A>>) == "20260102T030405Z-7f3a"
    assert_raise FunctionClauseError, fn -> Run.new_id(at, <<1>>) end
  end

  test "actor/1 is nil when unset or blank" do
    assert Run.actor(%{}) == nil
    assert Run.actor(%{"JUGGERNAUT_ACTOR" => "   "}) == nil
    assert Run.actor(%{"JUGGERNAUT_ACTOR" => "agent:x"}) == "agent:x"
  end

  test "enumerations are the documented ones" do
    assert Run.lanes() == [:inner, :gate, :release]
    assert Run.scope_kinds() == [:changed, :since, :files, :full]
    assert Result.scored?(:no_coverage)
    refute Result.scored?(%Result{mutant_id: "x", status: :ignored})
    assert Result.scored?(%Result{mutant_id: "x", status: :killed})
  end

  test "Mutant.mfa/1 and line/1" do
    mutant = hd(Juggernaut.Fixtures.run().mutants)
    assert Mutant.mfa(mutant) == "Demo.Grant.check/2"
    assert Mutant.line(mutant) == 41
  end
end
