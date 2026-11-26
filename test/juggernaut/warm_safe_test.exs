defmodule Juggernaut.WarmSafeTest do
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Cache.Footprint
  alias Juggernaut.Fixtures
  alias Juggernaut.Store
  alias Juggernaut.WarmSafe

  @backoff "Client.backoff/1:integer:0a91c3e"
  @function "Elixir.Demo.Client|backoff/1"

  @client """
  defmodule Demo.Client do
    defp backoff(attempt), do: min(attempt, 10)
  end
  """

  defp hashes, do: %{"lib/demo/client.ex" => Footprint.file(@client)}
  defp hash, do: Footprint.resolve(Footprint.file(@client), @function)

  defp evidence(overrides \\ %{}) do
    Map.merge(
      %{
        function: @function,
        file: "lib/demo/client.ex",
        hash: hash(),
        core?: false,
        pairs: 2,
        killed: 1,
        survived: 1,
        sources: ["run r1"],
        mutants: [@backoff]
      },
      overrides
    )
  end

  defp pair(warm, fresh, overrides \\ %{}) do
    Map.merge(
      %{
        id: @backoff,
        function: @function,
        file: "lib/demo/client.ex",
        hash: hash(),
        warm: warm,
        fresh: fresh,
        source: "run r1"
      },
      overrides
    )
  end

  describe "names" do
    test "a function key reads as MOD.FUN/ARITY and parses back" do
      assert WarmSafe.name(@function) == "Demo.Client.backoff/1"
      assert WarmSafe.parse_name("Demo.Client.backoff/1") == @function
      assert WarmSafe.parse_name(" Demo.Client.backoff/1 ") == @function
      assert WarmSafe.parse_name("Elixir.Demo.Client|backoff/1") == @function
      assert WarmSafe.parse_name("Demo.Client.valid?/2") == "Elixir.Demo.Client|valid?/2"
    end

    test "anything else is not a function" do
      for text <- ["Demo.Client", "backoff/1", "demo.client.backoff/1", "Demo.Client.f/x", ""] do
        assert WarmSafe.parse_name(text) == nil, text
      end
    end

    test "a mutant's function key" do
      [_relational, _boolean, backoff | _] = Fixtures.run().mutants
      assert WarmSafe.function_key(backoff) == @function
    end
  end

  describe "the declarations file" do
    @describetag :tmp

    test "no file is no declarations; a written file reads back sorted", %{tmp_dir: dir} do
      assert WarmSafe.read(dir) == {:ok, %WarmSafe{}}

      declarations =
        %WarmSafe{}
        |> WarmSafe.declare(evidence(), "constants", "holsee", "2026-11-26T00:00:00Z")
        |> WarmSafe.declare(evidence(%{function: "Elixir.A|b/0"}), "x", nil, "t")

      assert :ok = WarmSafe.write(dir, declarations)
      assert {:ok, read} = WarmSafe.read(dir)
      assert Enum.map(read.entries, & &1["function"]) == ["Elixir.A|b/0", @function]

      text = File.read!(WarmSafe.path(dir))
      assert text == WarmSafe.encode(declarations) <> "\n"
      [first_key | _] = Regex.scan(~r/^      "(\w+)"/m, text) |> Enum.map(&List.last/1)
      assert first_key == "function"
      assert WarmSafe.file_name() == ".juggernaut.warm_safe.json"
    end

    test "a malformed file is a configuration error", %{tmp_dir: dir} do
      for {contents, message} <- [
            {"not json", "invalid JSON"},
            {~s({"format": 9, "entries": []}), "format 9 is not supported"},
            {~s({"entries": []}), ~s(expected {"format": 1)},
            {~s({"format": 1, "entries": [{"function": "x"}]}), "an entry lacks"},
            {~s({"format": 1, "entries": [1]}), "an entry lacks"}
          ] do
        File.write!(WarmSafe.path(dir), contents)
        assert {:error, error} = WarmSafe.read(dir)
        assert error.type == :config
        assert error.message =~ message, contents
        assert error.message =~ ".juggernaut.warm_safe.json"
      end
    end
  end

  describe "declare, ack, revoke and state" do
    test "a declaration records its evidence and hash, and replaces an older one" do
      declared = WarmSafe.declare(%WarmSafe{}, evidence(), "constants", "holsee", "t1")
      acked = WarmSafe.ack(declared, @function, "holsee", "t2")
      assert WarmSafe.acked?(WarmSafe.find(acked, @function))

      again = WarmSafe.declare(acked, evidence(%{pairs: 5}), "again", "holsee", "t3")
      assert [entry] = again.entries
      assert entry["reason"] == "again" and entry["ack"] == nil
      assert entry["evidence"]["pairs"] == 5
      assert entry["evidence"]["mutants"] == [@backoff]
      assert entry["name"] == "Demo.Client.backoff/1"
      assert entry["function_hash"] == hash()
      assert WarmSafe.revoke(again, @function).entries == []
      assert WarmSafe.find(again, "Elixir.A|b/0") == nil
    end

    test "ack touches only the named declaration" do
      declarations =
        %WarmSafe{}
        |> WarmSafe.declare(evidence(), "r", nil, "t")
        |> WarmSafe.declare(evidence(%{function: "Elixir.A|b/0"}), "r", nil, "t")
        |> WarmSafe.ack("Elixir.A|b/0", "holsee", "t2")

      refute WarmSafe.acked?(WarmSafe.find(declarations, @function))
      assert WarmSafe.acked?(WarmSafe.find(declarations, "Elixir.A|b/0"))
      refute WarmSafe.acked?(%{"ack" => %{"by" => ""}})
    end

    test "a declaration lapses with its function, waits for an ack on core, else applies" do
      entry = %{"function_hash" => "h", "core" => false, "ack" => nil}

      assert WarmSafe.state(entry, "other", false) == :lapsed
      assert WarmSafe.state(entry, nil, false) == :lapsed
      assert WarmSafe.state(entry, "h", false) == :applies
      assert WarmSafe.state(entry, "h", true) == :unacked
      assert WarmSafe.state(%{entry | "core" => true}, "h", false) == :unacked

      acked = %{entry | "ack" => %{"by" => "holsee", "at" => "t"}}
      assert WarmSafe.state(acked, "h", true) == :applies
      assert WarmSafe.state(acked, "other", true) == :lapsed
    end
  end

  describe "settled/4" do
    setup do
      run = Fixtures.run()
      declarations = WarmSafe.declare(%WarmSafe{}, evidence(), "r", "holsee", "t")
      %{run: run, declarations: declarations}
    end

    test "the functions whose declarations apply", %{run: run, declarations: d} do
      assert WarmSafe.settled(d, :gate, run.mutants, hashes()) == MapSet.new([@function])
      assert WarmSafe.settled(d, :inner, run.mutants, hashes()) == MapSet.new([@function])
    end

    test "none in the release lane", %{run: run, declarations: d} do
      assert WarmSafe.settled(d, :release, run.mutants, hashes()) == MapSet.new()
    end

    test "a changed or missing function is not settled", %{run: run, declarations: d} do
      changed = %{"lib/demo/client.ex" => Footprint.file(String.replace(@client, "10", "11"))}
      assert WarmSafe.settled(d, :gate, run.mutants, changed) == MapSet.new()
      assert WarmSafe.settled(d, :gate, run.mutants, %{}) == MapSet.new()
    end

    test "core code waits for an ack", %{run: run, declarations: d} do
      core = Enum.map(run.mutants, &%{&1 | core?: true})
      assert WarmSafe.settled(d, :gate, core, hashes()) == MapSet.new()

      acked = WarmSafe.ack(d, @function, "holsee", "t")
      assert WarmSafe.settled(acked, :gate, core, hashes()) == MapSet.new([@function])
    end
  end

  describe "pairs" do
    defp boot_run(warm, fresh_status, selection \\ :boot) do
      run = Fixtures.run()

      results =
        Map.update!(run.results, @backoff, &%{&1 | selection: selection, status: fresh_status})

      %{run | results: results, boot_lane: %{warm: warm}}
    end

    test "a boot-set mutant tried warm and scored fresh is a pair, with the run's hash" do
      run = boot_run(%{@backoff => %{status: :killed, hash: "h1"}}, :survived)

      assert WarmSafe.pairs(run, "run x") == [
               %{
                 id: @backoff,
                 function: @function,
                 file: "lib/demo/client.ex",
                 hash: "h1",
                 warm: :killed,
                 fresh: :survived,
                 source: "run x"
               }
             ]
    end

    test "no pair without both outcomes, a boot-lane result, or the mutant" do
      warm = %{@backoff => %{status: :killed, hash: "h1"}}

      assert WarmSafe.pairs(boot_run(warm, :harness_error), "s") == []
      assert WarmSafe.pairs(boot_run(warm, :killed, :tests), "s") == []

      assert WarmSafe.pairs(boot_run(%{"gone" => %{status: :killed, hash: "h"}}, :killed), "s") ==
               []

      assert WarmSafe.pairs(boot_run(%{}, :killed), "s") == []
      assert WarmSafe.pairs(Fixtures.run(), "s") == []
      assert WarmSafe.pairs_of([], %{}, nil, "s") == []
    end

    test "evidence at the current hash allows a declaration only when every pair agrees" do
      agreed = [
        pair(:killed, :killed),
        pair(:survived, :survived, %{id: "b", source: "verify v"})
      ]

      e = WarmSafe.evidence(agreed, @function, "f", hash(), false)

      assert e.allows? and e.pairs == 2 and e.killed == 1 and e.survived == 1
      assert e.sources == ["run r1", "verify v"]
      assert e.mutants == [@backoff, "b"] |> Enum.sort()
      assert e.disagreed == [] and e.stale == 0 and e.file == "f" and e.hash == hash()

      mixed = WarmSafe.evidence([pair(:killed, :survived) | agreed], @function, "f", hash(), true)
      refute mixed.allows?
      assert mixed.core?

      assert [%{id: @backoff, warm: :killed, fresh: :survived, source: "run r1"}] =
               mixed.disagreed
    end

    test "pairs at another hash or of another function are not evidence" do
      pairs = [pair(:killed, :killed, %{hash: "old"}), pair(:killed, :killed, %{function: "x"})]
      e = WarmSafe.evidence(pairs, @function, "f", hash(), false)
      refute e.allows?
      assert e.pairs == 0 and e.stale == 1
      refute WarmSafe.evidence([pair(:killed, :killed)], @function, "f", nil, false).allows?
    end

    test "merge keeps each distinct pair once, the newer source winning" do
      old = [pair(:killed, :killed), pair(:killed, :killed, %{id: "b"})]
      new = [pair(:killed, :killed, %{source: "verify v"}), pair(:killed, :survived)]
      merged = WarmSafe.merge(old, new)

      assert length(merged) == 3
      assert Enum.map(merged, & &1.id) == [@backoff, @backoff, "b"]
      assert Enum.find(merged, &(&1.fresh == :killed and &1.id == @backoff)).source == "verify v"
    end

    @tag :tmp
    test "--verify's pairs are kept under the store and merged on write", %{tmp_dir: dir} do
      store = Store.root(dir)
      assert WarmSafe.read_verified(store) == []

      assert :ok = WarmSafe.write_verified(store, [pair(:killed, :killed)])
      assert :ok = WarmSafe.write_verified(store, [pair(:survived, :survived, %{id: "b"})])

      assert [%{id: @backoff, warm: :killed}, %{id: "b", fresh: :survived}] =
               WarmSafe.read_verified(store)

      File.write!(
        WarmSafe.verified_file(store),
        ~s({"format": 1, "pairs": [{"id": 1}, ) <>
          ~s({"id": "c", "function": "f", "file": "x", "hash": "h", "warm": "x", "fresh": "killed"}]})
      )

      assert WarmSafe.read_verified(store) == []
      File.write!(WarmSafe.verified_file(store), "[]")
      assert WarmSafe.read_verified(store) == []
    end
  end
end
