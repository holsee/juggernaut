defmodule Juggernaut.Contract do
  @moduledoc """
  The contract of the documents agents read (HOL-205): the JSON Schema kept in the agent
  output guide (`guides/agent-output.md`, its `## Schema` section) and the guide's own
  examples. A fenced `json` block that follows a `<!-- contract: NAME -->` line is the
  schema (`NAME` is `schema`) or an example of the definition `NAME`.
  """

  import ExUnit.Assertions

  alias Juggernaut.SchemaCheck

  @guide Path.expand("../../guides/agent-output.md", __DIR__)
  @external_resource @guide

  @doc "The guide's path."
  @spec guide() :: Path.t()
  def guide, do: @guide

  @doc "Every marked block of the guide: `{name, decoded JSON}`, in the guide's order."
  @spec blocks() :: [{String.t(), term()}]
  def blocks do
    ~r/<!-- contract: ([\w.]+) -->\n```json\n(.*?)\n```/s
    |> Regex.scan(File.read!(@guide), capture: :all_but_first)
    |> Enum.map(fn [name, json] -> {name, Jason.decode!(json)} end)
  end

  @doc "The schema of the guide."
  @spec schema() :: map()
  def schema do
    case for {"schema", schema} <- blocks(), do: schema do
      [schema] -> schema
      found -> flunk("expected one schema block in the guide, found #{length(found)}")
    end
  end

  @doc "The values a definition of `schema` takes (its `enum`, or its `$ref`'s)."
  @spec enum(map(), String.t()) :: list()
  def enum(schema, name), do: schema["definitions"][name]["enum"]

  @doc """
  Asserts that `document` (a decoded JSON value, or iodata of one JSON document) matches
  the definition `name`; the failure lists every error.
  """
  @spec assert_valid(map(), String.t(), term()) :: true
  def assert_valid(schema, name, document) do
    document = decode(document)
    errors = SchemaCheck.errors(schema, name, document)
    assert errors == [], "#{name} does not match the schema:\n" <> Enum.join(errors, "\n")
  end

  @doc """
  What of `schema` the `documents` (`{definition name, decoded document}`) never carry:
  `properties`, each property no document has (`definition.path.key`, a path from the
  definition that holds it, so a definition reached from several documents is counted
  once); `values`, each enumeration's values that no document has (keyed by the
  definition that holds it, or the path of an enumeration written in place; `null`, which
  is a matter of type, is left out); and
  `definitions`, each definition no document reaches. A property or a value that is in
  the schema but in no document is either dead or untested.
  """
  @spec uncovered(map(), [{String.t(), term()}]) :: %{
          properties: [String.t()],
          values: %{String.t() => list()},
          definitions: [String.t()]
        }
  def uncovered(schema, documents) do
    seen =
      documents
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Enum.reduce(%{}, fn {name, values}, acc ->
        walk(%{"$ref" => "#/definitions/" <> name}, values, name, schema, acc)
      end)

    %{
      properties: for({{:property, path}, false} <- seen, do: path) |> Enum.sort(),
      values:
        for(
          {{:enum, at}, {allowed, values}} <- seen,
          missing = Enum.reject(allowed, &(is_nil(&1) or &1 in values)),
          missing != [],
          into: %{},
          do: {at, missing}
        ),
      definitions:
        Enum.sort(
          Map.keys(schema["definitions"]) -- for({{:definition, name}, true} <- seen, do: name)
        )
    }
  end

  defp walk(%{"$ref" => "#/definitions/" <> name}, values, _at, root, acc) do
    acc = Map.update(acc, {:definition, name}, values != [], &(&1 or values != []))
    walk(root["definitions"][name], values, name, root, acc)
  end

  defp walk(schema, values, at, root, acc),
    do: Enum.reduce(schema, acc, &keyword(&1, values, at, root, &2))

  defp keyword({"enum", allowed}, values, at, _root, acc),
    do:
      Map.update(acc, {:enum, at}, {allowed, values}, fn {_, seen} ->
        {allowed, seen ++ values}
      end)

  defp keyword({"anyOf", schemas}, values, at, root, acc),
    do: Enum.reduce(schemas, acc, &walk(&1, values, at, root, &2))

  defp keyword({"properties", properties}, values, at, root, acc) do
    maps = Enum.filter(values, &is_map/1)

    Enum.reduce(properties, acc, fn {key, property}, acc ->
      present = for %{^key => value} <- maps, do: value
      path = "#{at}.#{key}"
      acc = Map.update(acc, {:property, path}, present != [], &(&1 or present != []))
      walk(property, present, path, root, acc)
    end)
  end

  defp keyword({"additionalProperties", property}, values, at, root, acc) when is_map(property) do
    items = for map when is_map(map) <- values, value <- Map.values(map), do: value
    walk(property, items, "#{at}.*", root, acc)
  end

  defp keyword({"items", item}, values, at, root, acc) do
    items = for list when is_list(list) <- values, value <- list, do: value
    walk(item, items, "#{at}[]", root, acc)
  end

  defp keyword(_keyword, _values, _at, _root, acc), do: acc

  defp decode(document) when is_binary(document) or is_list(document),
    do: document |> IO.iodata_to_binary() |> Jason.decode!()

  defp decode(document), do: document
end
