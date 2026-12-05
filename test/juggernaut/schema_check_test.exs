defmodule Juggernaut.SchemaCheckTest do
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.SchemaCheck

  describe "type" do
    test "a list of types takes a value of any of them" do
      schema = %{"type" => ["string", "null"]}
      assert SchemaCheck.errors(schema, "x") == []
      assert SchemaCheck.errors(schema, nil) == []
      assert ["$: expected [\"string\", \"null\"], got 1"] = SchemaCheck.errors(schema, 1)
    end

    test "null is a type of its own" do
      assert SchemaCheck.errors(%{"type" => "null"}, nil) == []
      assert [_] = SchemaCheck.errors(%{"type" => "null"}, false)
      assert [_] = SchemaCheck.errors(%{"type" => "string"}, nil)
    end
  end

  describe "additionalProperties false" do
    test "names each key the properties do not list" do
      schema = %{"properties" => %{"a" => %{}}, "additionalProperties" => false}
      assert SchemaCheck.errors(schema, %{"a" => 1}) == []
      assert SchemaCheck.errors(schema, %{"a" => 1, "b" => 2}) == ["$: unexpected key b"]
    end

    test "true allows any key" do
      schema = %{"properties" => %{"a" => %{}}, "additionalProperties" => true}
      assert SchemaCheck.errors(schema, %{"b" => 2}) == []
    end
  end

  describe "const" do
    test "takes only that value" do
      assert SchemaCheck.errors(%{"const" => 1}, 1) == []
      assert SchemaCheck.errors(%{"const" => 1}, 2) == ["$: expected 1, got 2"]
    end
  end

  test "errors/3 checks a value against one definition" do
    schema = %{"definitions" => %{"n" => %{"type" => "integer"}}}
    assert SchemaCheck.errors(schema, "n", 1) == []
    assert ["$: expected integer, got \"x\""] = SchemaCheck.errors(schema, "n", "x")
    assert ["$: no definition m"] = SchemaCheck.errors(schema, "m", 1)
  end

  test "a keyword the check does not know fails it" do
    assert ["$: schema keywords not supported by the check: [\"oneOf\"]"] =
             SchemaCheck.errors(%{"oneOf" => []}, 1)
  end
end
