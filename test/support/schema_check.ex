defmodule Juggernaut.SchemaCheck do
  @moduledoc """
  Checks a decoded JSON document against the subset of JSON Schema draft-07 that the
  mutation-testing-elements schema (`test/fixtures/mte/schema.json`) and the schema of the
  agent output guide (`guides/agent-output.md`) use: local `$ref`, `type` (one, or a list
  of them), `required`, `properties`, `additionalProperties` (a schema, or `false`),
  `items`, `enum` and `const` (which match exactly, so `3.0` is not `3`), `anyOf`,
  `pattern`, `minimum`, `maximum` and `uniqueItems`. A keyword it
  does not know fails the check, so a schema update that needs more is noticed rather than
  silently passed (DESIGN.md §16; a validator dependency is a non-goal).
  """

  @known ~w($schema $id $ref title description examples type required properties
            additionalProperties items enum const anyOf pattern minimum maximum uniqueItems
            definitions)

  @doc "The keywords the check knows."
  @spec keywords() :: [String.t()]
  def keywords, do: @known

  @doc "The errors of `document` against `schema` (both decoded, string keys); `[]` if valid."
  @spec errors(map(), term()) :: [String.t()]
  def errors(schema, document), do: check(schema, document, "$", schema)

  @doc "The errors of `document` against the definition `name` of `schema`."
  @spec errors(map(), String.t(), term()) :: [String.t()]
  def errors(schema, name, document),
    do: check(%{"$ref" => "#/definitions/" <> name}, document, "$", schema)

  defp check(%{"$ref" => "#/definitions/" <> name}, value, path, root) do
    case root["definitions"][name] do
      nil -> ["#{path}: no definition #{name}"]
      schema -> check(schema, value, path, root)
    end
  end

  defp check(schema, value, path, root) do
    case Map.keys(schema) -- @known do
      [] -> Enum.flat_map(schema, &keyword(&1, value, path, root, schema))
      unknown -> ["#{path}: schema keywords not supported by the check: #{inspect(unknown)}"]
    end
  end

  defp keyword({"additionalProperties", false}, value, path, _root, schema)
       when is_map(value) do
    listed = Map.keys(Map.get(schema, "properties", %{}))

    for key <- value |> Map.keys() |> Enum.sort(),
        key not in listed,
        do: "#{path}: unexpected key #{key}"
  end

  defp keyword(keyword, value, path, root, _schema), do: keyword(keyword, value, path, root)

  defp keyword({"type", types}, value, path, _root) when is_list(types) do
    if Enum.any?(types, &type?(&1, value)),
      do: [],
      else: ["#{path}: expected #{inspect(types)}, got #{inspect(value)}"]
  end

  defp keyword({"type", type}, value, path, _root),
    do: if(type?(type, value), do: [], else: ["#{path}: expected #{type}, got #{inspect(value)}"])

  defp keyword({"required", keys}, value, path, _root) when is_map(value),
    do: for(key <- keys, not Map.has_key?(value, key), do: "#{path}: missing required #{key}")

  defp keyword({"properties", properties}, value, path, root) when is_map(value) do
    Enum.flat_map(properties, fn {key, schema} ->
      if Map.has_key?(value, key), do: check(schema, value[key], "#{path}.#{key}", root), else: []
    end)
  end

  defp keyword({"additionalProperties", schema}, value, path, root)
       when is_map(value) and is_map(schema),
       do: Enum.flat_map(value, fn {key, item} -> check(schema, item, "#{path}.#{key}", root) end)

  defp keyword({"items", schema}, value, path, root) when is_list(value) do
    value
    |> Enum.with_index()
    |> Enum.flat_map(fn {item, index} -> check(schema, item, "#{path}[#{index}]", root) end)
  end

  defp keyword({"anyOf", schemas}, value, path, root) do
    if Enum.any?(schemas, &(check(&1, value, path, root) == [])),
      do: [],
      else: ["#{path}: #{inspect(value)} matches none of #{inspect(schemas)}"]
  end

  defp keyword({"enum", allowed}, value, path, _root),
    do:
      if(value in allowed,
        do: [],
        else: ["#{path}: #{inspect(value)} not in #{inspect(allowed)}"]
      )

  defp keyword({"const", expected}, value, path, _root),
    do:
      if(value === expected,
        do: [],
        else: ["#{path}: expected #{inspect(expected)}, got #{inspect(value)}"]
      )

  defp keyword({"pattern", pattern}, value, path, _root) when is_binary(value) do
    if Regex.match?(Regex.compile!(pattern), value),
      do: [],
      else: ["#{path}: #{inspect(value)} does not match #{pattern}"]
  end

  defp keyword({"minimum", min}, value, path, _root) when is_number(value),
    do: if(value >= min, do: [], else: ["#{path}: #{value} below #{min}"])

  defp keyword({"maximum", max}, value, path, _root) when is_number(value),
    do: if(value <= max, do: [], else: ["#{path}: #{value} above #{max}"])

  defp keyword({"uniqueItems", true}, value, path, _root) when is_list(value),
    do: if(Enum.uniq(value) == value, do: [], else: ["#{path}: items are not unique"])

  defp keyword(_keyword, _value, _path, _root), do: []

  defp type?("object", value), do: is_map(value)
  defp type?("array", value), do: is_list(value)
  defp type?("string", value), do: is_binary(value)
  defp type?("integer", value), do: is_integer(value)
  defp type?("number", value), do: is_number(value)
  defp type?("boolean", value), do: is_boolean(value)
  defp type?("null", value), do: is_nil(value)
end
