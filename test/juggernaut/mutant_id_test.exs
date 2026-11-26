defmodule Juggernaut.MutantIdTest do
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.MutantId

  @parts %{
    module: Notbot.Approvals.Grant,
    function: {:check, 2},
    clause: 1,
    path: [2, 0, 1],
    operator: :relational,
    variant: ">=",
    replacement: "a >= b"
  }

  describe "key/1" do
    test "names the mutant by module, function, clause, path, operator, variant and replacement" do
      assert MutantId.key(@parts) ==
               "Elixir.Notbot.Approvals.Grant|check/2|c1|p2.0.1|relational:>=|r" <>
                 MutantId.rhash("a >= b")
    end

    test "a family without a variant is written `-`, an empty path `p`" do
      key = MutantId.key(%{@parts | variant: nil, path: []})
      assert key =~ "|p|relational:-|r"
    end

    test "rhash is the first 12 hex digits of the replacement's SHA-256" do
      assert MutantId.rhash("") == "e3b0c44298fc"
      assert String.length(MutantId.rhash("a >= b")) == 12
    end

    test "every part changes the key" do
      base = MutantId.key(@parts)

      for {field, value} <- [
            module: Other,
            function: {:check, 3},
            clause: 0,
            path: [2, 0],
            operator: :conditional,
            variant: ">",
            replacement: "a > b"
          ] do
        refute MutantId.key(Map.put(@parts, field, value)) == base, inspect(field)
      end
    end
  end

  describe "short_ids/2" do
    test "an id is Alias.fun/arity:operator:h7" do
      key = MutantId.key(@parts)

      %{^key => id} =
        MutantId.short_ids([{key, Notbot.Approvals.Grant, {:check, 2}, :relational}])

      assert id =~ ~r/\AGrant\.check\/2:relational:[0-9a-f]{7}\z/
      assert MutantId.hash_part(id) == String.slice(sha(key), 0, 7)
    end

    test "colliding prefixes are widened, one digit at a time, until unique" do
      entries = for n <- 1..40, do: {"k#{n}", M, {:f, 1}, :integer}
      ids = MutantId.short_ids(entries, 1)
      hashes = ids |> Map.values() |> Enum.map(&MutantId.hash_part/1)

      assert length(Enum.uniq(hashes)) == 40

      for {key, id} <- ids do
        hash = MutantId.hash_part(id)
        assert String.starts_with?(sha(key), hash)
        shorter = String.slice(hash, 0, String.length(hash) - 1)
        others = for {other, _id} <- ids, other != key, do: sha(other)

        if shorter != "",
          do:
            assert(
              Enum.any?(others, &String.starts_with?(&1, shorter)),
              "#{key} widened needlessly"
            )
      end
    end

    test "no entries give no ids" do
      assert MutantId.short_ids([]) == %{}
    end

    test "the same keys always get the same ids" do
      entries = for n <- 1..20, do: {"k#{n}", M, {:f, 1}, :integer}
      assert MutantId.short_ids(entries, 1) == MutantId.short_ids(Enum.reverse(entries), 1)
    end
  end

  describe "find/2" do
    setup do
      mutants = [
        %{id: "A.f/1:integer:abcd123", key: "ka"},
        %{id: "A.f/1:integer:abcd999", key: "kb"},
        %{id: "B.g/0:atom:0123456", key: "kc"}
      ]

      %{mutants: mutants}
    end

    test "by short id, key, hash part or unique prefix of 4 or more", %{mutants: mutants} do
      assert {:ok, %{key: "ka"}} = MutantId.find(mutants, "A.f/1:integer:abcd123")
      assert {:ok, %{key: "kb"}} = MutantId.find(mutants, "kb")
      assert {:ok, %{key: "kc"}} = MutantId.find(mutants, "0123456")
      assert {:ok, %{key: "ka"}} = MutantId.find(mutants, "abcd1")
      assert {:ok, %{key: "kc"}} = MutantId.find(mutants, "0123")
    end

    test "an ambiguous prefix lists the candidates", %{mutants: mutants} do
      assert MutantId.find(mutants, "abcd") ==
               {:error, {:ambiguous, ["A.f/1:integer:abcd123", "A.f/1:integer:abcd999"]}}
    end

    test "a prefix under 4 digits, a non-hex or an unmatched one is unknown", %{mutants: mutants} do
      assert MutantId.find(mutants, "012") == {:error, :unknown}
      assert MutantId.find(mutants, "zzzz") == {:error, :unknown}
      assert MutantId.find(mutants, "fff0") == {:error, :unknown}
    end

    test "a prefix counts characters, not bytes" do
      mutants = [%{id: "A.f/1:integer:ééé12", key: "k"}]
      # Two characters in four bytes.
      assert MutantId.find(mutants, "éé") == {:error, :unknown}
      assert {:ok, %{key: "k"}} = MutantId.find(mutants, "ééé1")
    end

    test "a hash part that is also a prefix of another names only its own mutant" do
      mutants = [
        %{id: "A.f/1:integer:abcd123", key: "ka"},
        %{id: "A.f/1:integer:abcd1234", key: "kb"}
      ]

      assert {:ok, %{key: "ka"}} = MutantId.find(mutants, "abcd123")
    end

    test "a query naming two mutants exactly lists them both" do
      mutants = [
        %{id: "A.f/1:integer:abcd123", key: "kb"},
        %{id: "B.g/1:atom:ffff000", key: "abcd123"}
      ]

      assert MutantId.find(mutants, "abcd123") ==
               {:error, {:ambiguous, ["A.f/1:integer:abcd123", "B.g/1:atom:ffff000"]}}
    end
  end

  defp sha(text), do: :sha256 |> :crypto.hash(text) |> Base.encode16(case: :lower)
end
