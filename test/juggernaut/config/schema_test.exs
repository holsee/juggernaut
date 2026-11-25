defmodule Juggernaut.Config.SchemaTest do
  @moduledoc """
  The validators of `Juggernaut.Config.Schema`, called directly with the values a
  `.juggernaut.exs` may hold, and the messages they give (`DESIGN.md` §4).
  """
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Config.Schema
  alias Juggernaut.Operators.Catalog

  test "schema/0 and docs/0 describe every key" do
    assert %NimbleOptions{} = Schema.schema()
    assert Schema.docs() =~ "`:refuse_env`"
    assert Schema.docs() =~ "`:paths`"
  end

  test "non_empty_strings/1 takes a non-empty list of non-empty strings" do
    assert Schema.non_empty_strings(["lib", "src"]) == {:ok, ["lib", "src"]}

    for bad <- [["lib", ""], ["lib", :src], [], "lib"] do
      assert Schema.non_empty_strings(bad) ==
               {:error, "expected a non-empty list of strings, got: #{inspect(bad)}"}
    end
  end

  test "operators/1 takes :default, :all or known families and categories" do
    assert Schema.operators(:default) == {:ok, :default}
    assert Schema.operators(:all) == {:ok, :all}
    assert Schema.operators([:relational, :literal]) == {:ok, [:relational, :literal]}

    assert Schema.operators([]) ==
             {:error,
              "an empty list selects no operators, so nothing would be scored; " <>
                "use :default, :all or name at least one family or category"}

    assert Schema.operators([:relational, :nope, :other]) ==
             {:error,
              "unknown operator :nope; valid families: " <>
                Enum.join(Catalog.families(), ", ") <>
                "; valid categories: " <> Enum.join(Catalog.categories(), ", ")}

    for bad <- [:some, "relational"] do
      assert Schema.operators(bad) ==
               {:error,
                "expected :default, :all or a list of operator names, got: #{inspect(bad)}"}
    end
  end

  test "calls/2 takes the call shapes, positions only where allowed" do
    with_positions = "{Mod, :fun}, {Mod, :fun, arity} or {Mod, :fun, arity, [positions]}"
    without = "{Mod, :fun} or {Mod, :fun, arity}"

    good = [{Ecto.Query, :from}, {:*, :where, 3}, {M, :f, 0}, {M, :f, 2, [0, 1]}, {M, :f, 1, []}]
    assert Schema.calls(good, true) == {:ok, good}
    assert Schema.calls([{M, :f}, {M, :f, 0}], false) == {:ok, [{M, :f}, {M, :f, 0}]}

    for bad <- [
          {"M", :f},
          {M, "f"},
          {"M", :f, 1},
          {M, "f", 1},
          {M, :f, -1},
          {M, :f, 1.0},
          {M, :f, "1"},
          {"M", :f, 1, [0]},
          {M, "f", 1, [0]},
          {M, :f, -1, [0]},
          {M, :f, 1, 0},
          {M, :f, 1, [-1]},
          {M, :f, 1, [0, -1]},
          {M, :f, 1, ["a"]},
          {M},
          :m
        ] do
      assert Schema.calls([{M, :ok}, bad], true) ==
               {:error, "invalid call #{inspect(bad)}, expected #{with_positions}"}
    end

    assert Schema.calls([{M, :f, 1, [0]}], false) ==
             {:error, "invalid call {M, :f, 1, [0]}, expected #{without}"}

    assert Schema.calls({M, :f}, true) ==
             {:error, "expected a list of #{with_positions}, got: {M, :f}"}

    assert Schema.calls(:none, false) == {:error, "expected a list of #{without}, got: :none"}
  end

  test "env/1 takes {name, template} strings with a non-empty name" do
    assert Schema.env([{"A", "x"}, {"B", ""}]) == {:ok, [{"A", "x"}, {"B", ""}]}
    assert Schema.env([]) == {:ok, []}

    for bad <- [[{"A", "x"}, {"", "x"}], [{"A", "x"}, {:B, "x"}], [{"A", :x}], [:a], "A"] do
      assert Schema.env(bad) ==
               {:error, "expected {name, template} strings, got: #{inspect(bad)}"}
    end
  end

  test "refuse_env/1 takes :secrets or regex sources that compile" do
    assert Schema.refuse_env(:secrets) == {:ok, :secrets}
    assert Schema.refuse_env(["^MY_", "TOKEN"]) == {:ok, ["^MY_", "TOKEN"]}
    assert Schema.refuse_env(["^MY_", "(open"]) == {:error, ~s(invalid regex "(open")}
    assert Schema.refuse_env(["^MY_", :token]) == {:error, "invalid regex :token"}

    for bad <- [:none, "TOKEN"] do
      assert Schema.refuse_env(bad) ==
               {:error, "expected :secrets or a list of regex strings, got: #{inspect(bad)}"}
    end
  end

  test "multiplier/1 takes a number greater than 1.0" do
    assert Schema.multiplier(1.5) == {:ok, 1.5}
    assert Schema.multiplier(2) == {:ok, 2}

    for bad <- [1.0, 1, 0.5, "2"] do
      assert Schema.multiplier(bad) ==
               {:error, "expected a number greater than 1.0, got: #{inspect(bad)}"}
    end
  end
end
