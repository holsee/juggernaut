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

  defp decode(document) when is_binary(document) or is_list(document),
    do: document |> IO.iodata_to_binary() |> Jason.decode!()

  defp decode(document), do: document
end
