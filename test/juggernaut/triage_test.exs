defmodule Juggernaut.TriageTest do
  use Juggernaut.UnitCase, async: true

  import Juggernaut.CacheHelpers, only: [project!: 0, source: 0, write!: 3]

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
end
