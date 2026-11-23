defmodule Juggernaut.Store.CodecTest do
  use ExUnit.Case, async: true

  alias Juggernaut.Error
  alias Juggernaut.Fixtures
  alias Juggernaut.Store.Codec
  alias Juggernaut.Store.Layout
  alias Juggernaut.Store.Runs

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

  describe "a field of the wrong type fails the decode instead of raising" do
    setup do
      run = Fixtures.run()
      %{run: Codec.encode(run), mutant: Codec.encode(hd(run.mutants))}
    end

    test "in a run", %{run: run} do
      for {key, value} <- [
            {"scope", "oops"},
            {"phases", "x"},
            {"phases", ["x"]},
            {"summary", 7},
            {"recycles", "x"},
            {"started_at", 5},
            {"lane", 3}
          ] do
        assert {:error, "cannot decode run: " <> _} = Codec.decode(:run, Map.put(run, key, value)),
               "#{key} => #{inspect(value)}"
      end
    end

    test "in a mutant or a result", %{mutant: mutant} do
      for {key, value} <- [{"location", "41:5"}, {"function", 12}, {"module", [1]}] do
        assert {:error, "cannot decode mutant: " <> _} =
                 Codec.decode(:mutant, Map.put(mutant, key, value)),
               "#{key} => #{inspect(value)}"
      end

      result = Codec.encode(Fixtures.run().results["Grant.check/2:relational:4be1c09"])

      assert {:error, "cannot decode result: " <> _} =
               Codec.decode(:result, %{result | "tests" => 1})
    end

    @tag :tmp_dir
    test "and a run.json holding one is a usage error from Runs.load/2", %{run: run, tmp_dir: dir} do
      {:ok, :created} = Layout.ensure(dir)
      :ok = Runs.write(dir, Fixtures.run())
      path = Layout.run_file(dir, run["id"])
      File.write!(path, Jason.encode!(Map.put(run, "scope", "oops")))

      assert {:error, %Error{type: :usage, message: message}} =
               Runs.load(dir, run["id"])

      assert message =~ "cannot read run #{run["id"]}: cannot decode run"
    end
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
