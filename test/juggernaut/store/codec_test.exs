defmodule Juggernaut.Store.CodecTest do
  use ExUnit.Case, async: true

  alias Juggernaut.Fixtures
  alias Juggernaut.Store.Codec

  defp round_trip(kind, struct) do
    json = struct |> Codec.encode() |> Jason.encode!() |> Jason.decode!()
    assert {:ok, decoded} = Codec.decode(kind, json)
    decoded
  end

  test "every mutant and result of the fixture survives a JSON round trip" do
    run = Fixtures.run()

    for mutant <- run.mutants, do: assert(round_trip(:mutant, mutant) == mutant)
    for {_id, result} <- run.results, do: assert(round_trip(:result, result) == result)
  end

  test "a run survives a JSON round trip without its mutants and results" do
    run = Fixtures.run()
    assert round_trip(:run, run) == %{run | mutants: [], results: %{}}
  end

  test "a run with no summary and no finish time round trips" do
    run = Fixtures.run(summary: nil, finished_at: nil, recycles: [])
    assert round_trip(:run, run) == %{run | mutants: [], results: %{}}
  end

  test "encoded keys are strings and enumerations are strings" do
    encoded = Codec.encode(hd(Fixtures.run().mutants))
    assert encoded["module"] == "Elixir.Demo.Grant"
    assert encoded["function"] == "check/2"
    assert encoded["location"] == %{"start" => [41, 5], "end" => [41, 10]}
    assert encoded["core"] == true
  end

  test "an unknown enumeration value fails the decode instead of creating an atom" do
    encoded = Codec.encode(Fixtures.run().results["Grant.check/2:relational:4be1c09"])

    assert {:error, message} = Codec.decode(:result, %{encoded | "status" => "vaporised"})
    assert message =~ "cannot decode result"
    assert message =~ "vaporised"
  end

  test "a missing required key or a non-object fails the decode" do
    assert {:error, message} = Codec.decode(:phase, %{"name" => "plan"})
    assert message =~ "cannot decode phase"
    assert {:error, _} = Codec.decode(:run, [1, 2])
  end

  test "summary count keys from a newer writer are kept as strings" do
    summary = Fixtures.run().summary
    encoded = Codec.encode(summary) |> put_in(["counts", "vaporised"], 2)
    assert {:ok, decoded} = Codec.decode(:summary, encoded)
    assert decoded.counts["vaporised"] == 2
    assert decoded.counts[:killed] == 2
  end

  test "atom!/2 accepts nil and known values only" do
    assert Codec.atom!(nil, [:a]) == nil
    assert Codec.atom!("a", [:a]) == :a
    assert_raise ArgumentError, fn -> Codec.atom!("b", [:a]) end
  end
end
