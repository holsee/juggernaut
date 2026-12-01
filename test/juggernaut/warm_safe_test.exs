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

  describe "what each part does exactly (HOL-147)" do
    @describetag :tmp

    defp declaration(function, extra \\ %{}) do
      Map.merge(
        %{"function" => function, "file" => "f", "reason" => "r", "function_hash" => "h"},
        extra
      )
    end

    defp document(entries), do: Jason.encode!(%{"format" => 1, "entries" => entries})
    defp document_pairs(pairs), do: Jason.encode!(%{"format" => 1, "pairs" => pairs})

    defp ids(count),
      do: for(n <- count..1//-1, do: "m" <> String.pad_leading("#{n}", 2, "0"))

    test "each malformed file is a config error with its own message, naming the file",
         %{tmp_dir: dir} do
      expected = ~s(expected {"format": 1, "entries": [...]})

      for {text, message} <- [
            {~s({"format": 1, "entries": {}}), expected},
            {~s({"format": 1}), expected},
            {~s({"format": 2, "entries": []}), "format 2 is not supported (expected 1)"},
            {document([declaration("a"), %{"function" => "b"}]),
             "an entry lacks a function, file, reason or function_hash"}
          ] do
        File.write!(WarmSafe.path(dir), text)
        assert {:error, error} = WarmSafe.read(dir)
        assert error.message == ".juggernaut.warm_safe.json: " <> message
        assert error.details == %{file: ".juggernaut.warm_safe.json"}
      end
    end

    test "entries are read and written sorted by function", %{tmp_dir: dir} do
      File.write!(WarmSafe.path(dir), document([declaration("c"), declaration("a")]))
      assert {:ok, read} = WarmSafe.read(dir)
      assert Enum.map(read.entries, & &1["function"]) == ["a", "c"]

      text = WarmSafe.encode(%WarmSafe{entries: [declaration("z"), declaration("m")]})
      assert Regex.scan(~r/"function": "(\w)"/, text, capture: :all_but_first) == [["m"], ["z"]]
    end

    test "known keys come first in their order, then any others sorted" do
      entry = declaration("a", %{"zeta" => 1, "alpha" => 2, "ack" => nil})
      text = WarmSafe.encode(%WarmSafe{entries: [entry]})
      keys = Regex.scan(~r/^      "(\w+)":/m, text, capture: :all_but_first)

      assert List.flatten(keys) == ~w(function file function_hash reason ack alpha zeta)
    end

    test "a file that cannot be written is a filesystem error", %{tmp_dir: dir} do
      File.mkdir_p!(Path.join(WarmSafe.path(dir), "in_the_way"))

      assert {:error, error} = WarmSafe.write(dir, %WarmSafe{})
      assert {error.type, error.category, error.retry} == {:infrastructure, "filesystem", false}
      assert error.message =~ ~r/\Acannot write \.juggernaut\.warm_safe\.json: :e\w+\z/

      store = Store.root(dir)
      File.mkdir_p!(Path.join(WarmSafe.verified_file(store), "in_the_way"))
      assert {:error, error} = WarmSafe.write_verified(store, [pair(:killed, :killed)])
      assert {error.category, error.retry} == {"filesystem", false}
      assert error.message =~ ~r/\Acannot write the verified pairs: :e\w+\z/
    end

    test "a declaration is the evidence's function, hash and counts, by whom and when" do
      declared =
        WarmSafe.declare(%WarmSafe{}, evidence(%{core?: true}), "constants", "holsee", "t1")

      assert declared.entries == [
               %{
                 "function" => @function,
                 "name" => "Demo.Client.backoff/1",
                 "file" => "lib/demo/client.ex",
                 "function_hash" => hash(),
                 "reason" => "constants",
                 "evidence" => %{
                   "pairs" => 2,
                   "killed" => 1,
                   "survived" => 1,
                   "sources" => ["run r1"],
                   "mutants" => [@backoff]
                 },
                 "by" => "holsee",
                 "at" => "t1",
                 "core" => true,
                 "ack" => nil
               }
             ]
    end

    test "an ack is added to a declaration the file wrote without one, and leaves the others" do
      other = declaration("b")
      declarations = %WarmSafe{entries: [declaration("a"), other]}

      assert [acked, ^other] = WarmSafe.ack(declarations, "a", "holsee", "t").entries
      assert acked["ack"] == %{"by" => "holsee", "at" => "t"}
    end

    test "a function's name splits its key at the first bar" do
      assert WarmSafe.name("Elixir.A|f/1|x") == "A.f/1|x"
    end

    test "a name parses only as a whole module, function and arity" do
      for {text, key} <- [
            {"A.f/1", "Elixir.A|f/1"},
            {"Client.backoff/1", "Elixir.Client|backoff/1"},
            {"A.B.f/1", "Elixir.A.B|f/1"},
            {"Ab.Cd.Ef.g/12", "Elixir.Ab.Cd.Ef|g/12"}
          ],
          do: assert(WarmSafe.parse_name(text) == key, text)

      for text <- [
            "x Demo.Client.f/1",
            "Demo.Client.f/1x",
            "Demo.Client./1",
            "Demo.Client.f/",
            "Demo-Client.f/1",
            "Demo_f/1"
          ],
          do: assert(WarmSafe.parse_name(text) == nil, text)
    end

    test "a warm result counts only as killed or survived, and only for a mutant of the run" do
      run = Fixtures.run()
      [backoff] = Enum.filter(run.mutants, &(&1.id == @backoff))
      boot = %{run.results[@backoff] | selection: :boot, status: :killed}

      for status <- [:timeout, :no_coverage] do
        warm = %{warm: %{@backoff => %{status: status, hash: "h"}}}
        assert WarmSafe.pairs_of([backoff], %{@backoff => boot}, warm, "s") == []
      end

      results = %{@backoff => boot, "gone" => %{boot | mutant_id: "gone"}}
      gone = %{warm: %{"gone" => %{status: :killed, hash: "h"}}}
      assert WarmSafe.pairs_of([backoff], results, gone, "s") == []
      assert WarmSafe.pairs_of([backoff], results, %{warm: %{}}, "s") == []
    end

    test "pairs come sorted by mutant id, however many" do
      run = Fixtures.run()
      [backoff] = Enum.filter(run.mutants, &(&1.id == @backoff))
      mutants = Enum.map(ids(40), &%{backoff | id: &1})
      boot = %{run.results[@backoff] | selection: :boot, status: :survived}
      results = Map.new(ids(40), &{&1, %{boot | mutant_id: &1}})
      warm = Map.new(ids(40), &{&1, %{status: :survived, hash: "h"}})

      assert Enum.map(WarmSafe.pairs_of(mutants, results, %{warm: warm}, "s"), & &1.id) ==
               Enum.sort(ids(40))
    end

    test "evidence counts each outcome, keeps a disagreement's own fields, and lists " <>
           "sources and mutants once, sorted" do
      pairs = [
        pair(:killed, :killed, %{id: "b", source: "z"}),
        pair(:killed, :killed, %{id: "a", source: "a"}),
        pair(:killed, :killed, %{id: "b", source: "a"}),
        pair(:survived, :survived, %{id: "c", source: "z"}),
        pair(:survived, :killed, %{id: "d", source: "z"})
      ]

      e = WarmSafe.evidence(pairs, @function, "f", hash(), false)
      assert {e.pairs, e.killed, e.survived} == {5, 3, 1}
      assert e.sources == ["a", "z"]
      assert e.mutants == ["a", "b", "c", "d"]
      assert e.disagreed == [%{id: "d", warm: :survived, fresh: :killed, source: "z"}]
    end

    test "with no hash there is no evidence, and only this function's other hashes are stale" do
      none = WarmSafe.evidence([pair(:killed, :killed, %{hash: nil})], @function, "f", nil, false)
      assert {none.pairs, none.allows?} == {0, false}

      pairs = [
        pair(:killed, :killed, %{hash: "old"}),
        pair(:killed, :killed, %{function: "x", hash: "older"})
      ]

      assert WarmSafe.evidence(pairs, @function, "f", hash(), false).stale == 1
    end

    test "merge sorts however many pairs it holds" do
      merged = WarmSafe.merge(Enum.map(ids(40), &pair(:killed, :killed, %{id: &1})), [])
      assert Enum.map(merged, & &1.id) == Enum.sort(ids(40))
    end

    test "--verify's pairs live at advise/verified.json, pretty-printed, each read back whole",
         %{tmp_dir: dir} do
      store = Store.root(dir)
      assert WarmSafe.verified_file(store) == Path.join([store, "advise", "verified.json"])

      written = pair(:killed, :survived, %{source: "verify v1"})
      assert :ok = WarmSafe.write_verified(store, [written])
      assert WarmSafe.read_verified(store) == [written]

      text = File.read!(WarmSafe.verified_file(store))
      assert String.starts_with?(text, "{\n  \"format\": 1,\n  \"pairs\": [\n")
      assert String.ends_with?(text, "}\n")
    end

    test "recorded pairs that are not whole are dropped; one without a source is verify's",
         %{tmp_dir: dir} do
      store = Store.root(dir)
      whole = %{"id" => "a", "function" => "f", "file" => "x", "hash" => "h"}
      whole = Map.merge(whole, %{"warm" => "survived", "fresh" => "killed"})
      broken = for key <- ~w(id function file hash), do: Map.put(whole, key, 1)
      bad = [Map.put(whole, "warm", "timeout"), Map.put(whole, "fresh", nil), "x"]

      File.mkdir_p!(Path.dirname(WarmSafe.verified_file(store)))
      File.write!(WarmSafe.verified_file(store), document_pairs(broken ++ bad ++ [whole]))

      assert WarmSafe.read_verified(store) == [
               %{
                 id: "a",
                 function: "f",
                 file: "x",
                 hash: "h",
                 warm: :survived,
                 fresh: :killed,
                 source: "verify"
               }
             ]

      File.write!(WarmSafe.verified_file(store), ~s({"format": 1, "pairs": "x"}))
      assert WarmSafe.read_verified(store) == []
    end
  end
end
