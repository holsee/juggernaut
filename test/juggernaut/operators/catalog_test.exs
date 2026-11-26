defmodule Juggernaut.Operators.CatalogTest do
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Operators.Catalog

  test "lists the 47 Mutare families, each in a known category" do
    families = Catalog.families()
    assert length(families) == 47
    assert length(Enum.uniq(families)) == 47
    assert Enum.all?(families, &(Catalog.category(&1) in Catalog.categories()))
    assert hd(families) == :arithmetic
    assert List.last(families) == :genserver
  end

  test "category/1 of an unknown name is nil" do
    assert Catalog.category(:relational) == :operator
    assert Catalog.category(:nope) == nil
  end

  test "expand/1 resolves defaults, families and categories in registry order" do
    assert Catalog.expand(:default) == Catalog.families()
    assert Catalog.expand(:all) == Catalog.families()
    assert Catalog.expand([:genserver, :relational]) == [:relational, :genserver]
    assert Catalog.expand([:pattern]) == [:pattern_swap, :pattern_wildcard]

    assert Catalog.expand([:clause, :integer]) == [
             :integer,
             :rescue_type,
             :guard_drop,
             :clause_drop
           ]
  end
end
