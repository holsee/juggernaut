defmodule Juggernaut.TriageTest do
  use Juggernaut.UnitCase, async: true

  import Juggernaut.CacheHelpers, only: [project!: 0, source: 0, write!: 3]

  alias Juggernaut.FileGuard
  alias Juggernaut.Mutant
  alias Juggernaut.Result
  alias Juggernaut.Triage

  @at "2026-11-24T10:00:00Z"

  setup do
    root = project!()
    on_exit(fn -> File.rm_rf!(root) end)
    %{root: root}
  end

  defp mutant(fun, core?, hash) do
    %Mutant{
      id: "Shop.#{fun}/1:integer:#{hash}",
      key: "Elixir.Shop|#{fun}/1|c0|p1|integer:succ|r#{hash}",
      file: "lib/shop.ex",
      module: Shop,
      function: {fun, 1},
      core?: core?
    }
  end

  defp hash_of(root, mutant), do: root |> Triage.function_hash(mutant) |> elem(0)

  defp claimed(root, mutants) do
    Enum.reduce(mutants, %Triage{}, fn mutant, triage ->
      Triage.claim(triage, mutant, hash_of(root, mutant), "same output", "agent:builder", @at)
    end)
  end

  test "a missing file is an empty triage", %{root: root} do
    assert Triage.read(root) == {:ok, %Triage{}}
  end

  test "claims round-trip through the file, sorted by key, in a stable layout", %{root: root} do
    price = mutant(:price, false, "aaaa111")
    total = mutant(:total, true, "bbbb222")
    triage = claimed(root, [total, price])

    assert Triage.write(root, triage) == :ok
    assert {:ok, read} = Triage.read(root)
    assert Enum.map(read.entries, & &1["key"]) == [price.key, total.key]

    text = File.read!(Triage.path(root))
    assert text == Triage.encode(read) <> "\n"
    assert text =~ ~s(\n  "entries": [\n    {\n      "key": "Elixir.Shop|price/1)
    assert [_, _] = Regex.scan(~r/"verdict": "equivalent"/, text)
    # A second write of what was read changes nothing.
    assert Triage.write(root, read) == :ok
    assert File.read!(Triage.path(root)) == text
  end

  test "the claims file is the project's own: written where the work is, refused on it (HOL-166)",
       %{root: root} do
    triage = claimed(root, [mutant(:total, true, "bbbb222")])
    # The guarded working directory is a scratch one: the project root, as mix runs there.
    FileGuard.put_cwd(root)
    assert Triage.write(root, triage) == :ok

    FileGuard.put_cwd(Triage.path(root))

    assert {:error, %Juggernaut.Error{category: "sandbox", details: details}} =
             Triage.write(root, triage)

    assert details.caller == "mix juggernaut.triage"
  end

  test "a claim made again replaces the old one and drops its ack", %{root: root} do
    total = mutant(:total, true, "bbbb222")
    triage = root |> claimed([total]) |> Triage.ack(total.key, "holsee", @at)
    assert [%{"ack" => %{"by" => "holsee"}}] = triage.entries

    again = Triage.claim(triage, total, "h2", "another reason", nil, @at)
    assert [%{"reason" => "another reason", "ack" => nil, "by" => nil}] = again.entries
  end

  test "a malformed file is a config error naming it", %{root: root} do
    for content <- [
          "{",
          ~s({"format": 2, "entries": []}),
          ~s({"format": 1, "entries": [{"key": 1}]}),
          "[]"
        ] do
      write!(root, ".juggernaut.triage.json", content)

      assert {:error, %{type: :config, message: ".juggernaut.triage.json: " <> _}} =
               Triage.read(root)
    end
  end

  test "find/2 names a claim by id, hash part, prefix or key; revoke/2 removes it", %{root: root} do
    price = mutant(:price, false, "aaaa111")
    triage = claimed(root, [price, mutant(:total, false, "bbbb222")])

    for query <- [price.id, "aaaa111", "aaaa", price.key] do
      assert {:ok, entry} = Triage.find(triage, query)
      assert entry["key"] == price.key
    end

    assert {:error, %{type: :usage}} = Triage.find(triage, "ffff")
    assert [%{"id" => "Shop.total/1:integer:bbbb222"}] = Triage.revoke(triage, price.key).entries
  end

  describe "state/3 and classify/3" do
    test "a non-core claim applies: the mutant is equivalent with its reason", %{root: root} do
      price = mutant(:price, false, "aaaa111")
      outcome = Triage.classify(claimed(root, [price]), [price], &hash_of(root, &1))

      assert [%Result{status: :equivalent, mutant_id: id, reason: reason}] = outcome.results
      assert id == price.id
      assert reason == "equivalent (agent:builder): same output"

      assert outcome.claims == [
               %{
                 "id" => price.id,
                 "core" => false,
                 "acked" => false,
                 "state" => "applies",
                 "reason" => "same output",
                 "by" => "agent:builder"
               }
             ]
    end

    test "an unacked core claim changes no status and is surfaced", %{root: root} do
      total = mutant(:total, true, "bbbb222")
      outcome = Triage.classify(claimed(root, [total]), [total], &hash_of(root, &1))

      assert outcome.results == []
      assert [%{"state" => "unacked", "core" => true, "acked" => false}] = outcome.claims
    end

    test "an acked core claim applies", %{root: root} do
      total = mutant(:total, true, "bbbb222")
      triage = root |> claimed([total]) |> Triage.ack(total.key, "holsee", @at)
      outcome = Triage.classify(triage, [total], &hash_of(root, &1))

      assert [%Result{status: :equivalent}] = outcome.results
      assert [%{"state" => "applies", "acked" => true}] = outcome.claims
    end

    test "a claim on a file that became core needs an ack", %{root: root} do
      price = mutant(:price, false, "aaaa111")
      triage = claimed(root, [price])
      outcome = Triage.classify(triage, [%{price | core?: true}], &hash_of(root, &1))
      assert [%{"state" => "unacked"}] = outcome.claims
    end

    test "a claim lapses when its function changes, not when another one does", %{root: root} do
      price = mutant(:price, false, "aaaa111")
      triage = claimed(root, [price])

      write!(root, "lib/shop.ex", String.replace(source(), "do: x\n", "do: x + 1\n"))

      assert [%{"state" => "applies"}] =
               Triage.classify(triage, [price], &hash_of(root, &1)).claims

      write!(root, "lib/shop.ex", String.replace(source(), "x * @rate", "x * @rate * 1"))
      outcome = Triage.classify(triage, [price], &hash_of(root, &1))
      assert outcome.results == []
      assert [%{"state" => "lapsed"}] = outcome.claims
    end

    test "mutants without a claim are left alone", %{root: root} do
      triage = claimed(root, [mutant(:price, false, "aaaa111")])

      assert Triage.classify(triage, [mutant(:total, false, "cccc333")], &hash_of(root, &1)) ==
               %{results: [], claims: []}
    end
  end

  test "function_hash/3 is nil for a file that cannot be read, and memoises", %{root: root} do
    gone = %{mutant(:price, false, "aaaa111") | file: "lib/gone.ex"}
    assert {nil, %{"lib/gone.ex" => nil}} = Triage.function_hash(root, gone)

    {hash, cache} = Triage.function_hash(root, mutant(:price, false, "aaaa111"))
    assert is_binary(hash)
    File.rm!(Path.join(root, "lib/shop.ex"))
    assert {^hash, ^cache} = Triage.function_hash(root, mutant(:price, false, "aaaa111"), cache)
  end

  describe "the file (HOL-144)" do
    defp read_text(root, text) do
      write!(root, ".juggernaut.triage.json", text)
      Triage.read(root)
    end

    defp entry(key, extra \\ %{}) do
      %{"key" => key, "id" => "id-" <> key, "file" => "lib/shop.ex"}
      |> Map.merge(%{"reason" => "same", "function_hash" => "h"})
      |> Map.merge(extra)
    end

    defp document(entries), do: Jason.encode!(%{"format" => 1, "entries" => entries})

    test "each malformed file is a config error with its own message, naming the file",
         %{root: root} do
      lacks = "an entry lacks a key, id, file, reason or function_hash"
      expected = ~s(expected {"format": 1, "entries": [...]})

      for {text, message} <- [
            {~s({"format": 2, "entries": []}), "format 2 is not supported (expected 1)"},
            {~s({"format": "1", "entries": []}), ~s|format "1" is not supported (expected 1)|},
            {~s({"format": 1, "entries": {}}), expected},
            {~s({"format": 1}), expected},
            {"[]", expected},
            {document([entry("a"), %{"key" => "b", "id" => "i"}]), lacks},
            {document([%{"key" => "k", "id" => "i", "file" => "f", "reason" => "r"}]), lacks},
            {document(["not an entry"]), lacks}
          ] do
        assert {:error, error} = read_text(root, text)
        assert error.type == :config
        assert error.message == ".juggernaut.triage.json: " <> message
        assert error.details == %{file: ".juggernaut.triage.json"}
      end
    end

    test "entries are read and written sorted by key, whatever their order in the file",
         %{root: root} do
      assert {:ok, triage} = read_text(root, document([entry("c"), entry("a"), entry("b")]))
      assert Enum.map(triage.entries, & &1["key"]) == ~w(a b c)

      unsorted = %Triage{entries: [entry("z"), entry("m")]}
      [m, z] = Regex.scan(~r/"key": "(\w)"/, Triage.encode(unsorted), capture: :all_but_first)
      assert {m, z} == {["m"], ["z"]}
    end

    test "known keys come first in a fixed order, then any others sorted; an ack is by, at" do
      claim =
        entry("k", %{"zeta" => 1, "alpha" => 2, "ack" => %{"at" => "t", "by" => "holsee"}})

      text = Triage.encode(%Triage{entries: [claim]})
      keys = Regex.scan(~r/^      "(\w+)":/m, text, capture: :all_but_first)

      assert List.flatten(keys) ==
               ~w(key id file reason function_hash ack alpha zeta)

      assert text =~ ~s("ack": {\n        "by": "holsee",\n        "at": "t"\n      })
    end

    test "a file that cannot be written is a filesystem error", %{root: root} do
      File.mkdir_p!(Path.join(Triage.path(root), "in_the_way"))

      assert {:error, error} = Triage.write(root, %Triage{})
      assert error.type == :infrastructure
      assert {error.category, error.retry} == {"filesystem", false}
      assert error.message =~ ~r/\Acannot write \.juggernaut\.triage\.json: :e\w+\z/
    end
  end

  describe "claims (HOL-144)" do
    test "a claim records the mutant, the hash, the reason, who and when" do
      total = mutant(:total, true, "bbbb222")

      assert [entry] = Triage.claim(%Triage{}, total, "h1", "same", "holsee", @at).entries

      assert entry == %{
               "key" => total.key,
               "id" => total.id,
               "file" => "lib/shop.ex",
               "verdict" => "equivalent",
               "reason" => "same",
               "function_hash" => "h1",
               "by" => "holsee",
               "at" => @at,
               "core" => true,
               "ack" => nil
             }
    end

    test "an id two claims share is ambiguous, naming both" do
      a = mutant(:price, false, "aaaa111")
      b = mutant(:total, false, "aaaa222")

      triage =
        %Triage{} |> Triage.claim(a, "h", "r", nil, @at) |> Triage.claim(b, "h", "r", nil, @at)

      assert {:error, error} = Triage.find(triage, "aaaa")
      assert error.type == :usage
      assert error.message == ~s(ambiguous id "aaaa": #{a.id}, #{b.id})
    end

    test "an ack is added to a claim the file wrote without one, and leaves the others" do
      other = entry("b")
      triage = %Triage{entries: [entry("a"), other]}

      assert [acked, ^other] = Triage.ack(triage, "a", "holsee", @at).entries
      assert acked["ack"] == %{"by" => "holsee", "at" => @at}
    end

    test "only an ack by a name counts" do
      for by <- ["", nil, 1] do
        entry = entry("a", %{"core" => true, "ack" => %{"by" => by, "at" => @at}})
        assert Triage.state(entry, "h", false) == :unacked
      end

      assert Triage.state(entry("a", %{"ack" => %{"by" => "holsee"}}), "h", true) == :applies
      assert Triage.state(entry("a", %{"ack" => %{"by" => "juggernaut"}}), "h", true) == :applies
    end

    test "a claim made on core code stays core in the summary after the code is not",
         %{root: root} do
      total = mutant(:total, true, "bbbb222")
      triage = claimed(root, [total])

      assert [%{"core" => true, "state" => "unacked"}] =
               Triage.classify(triage, [%{total | core?: false}], &hash_of(root, &1)).claims
    end

    test "a claim with no author says unknown in the result's reason", %{root: root} do
      price = mutant(:price, false, "aaaa111")
      triage = Triage.claim(%Triage{}, price, hash_of(root, price), "same output", nil, @at)

      assert [%Result{reason: "equivalent (unknown): same output"}] =
               Triage.classify(triage, [price], &hash_of(root, &1)).results
    end
  end
end
