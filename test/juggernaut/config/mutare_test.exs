defmodule Juggernaut.Config.MutareTest do
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Config.Mutare

  @notbot """
  # Only compile-time Ecto macros are routed raw.
  [
    call_routes: [
      {Ecto.Query, :from, :raw},
      {Ecto.Schema, :schema, :raw},
      {Ecto.Schema, :embedded_schema, :raw}
    ]
  ]
  """

  test "converts notbot's three Ecto routes to raw_calls, with a note on the piped value" do
    assert {:ok, config} = Mutare.parse(@notbot)

    assert %{
             raw_calls: [
               {Ecto.Query, :from},
               {Ecto.Schema, :schema},
               {Ecto.Schema, :embedded_schema}
             ],
             skip_calls: [],
             warnings: [],
             notes: [from, schema, embedded_schema]
           } = Mutare.convert(config)

    assert from ==
             "call route {Ecto.Query, :from, :raw} became {Ecto.Query, :from}, which mutates " <>
               "the value piped into the call, where Mutare kept it as written; to keep it, " <>
               "list the call per arity with its positions from 0: " <>
               "{Ecto.Query, :from, arity, [0, ..., arity - 1]}"

    assert schema =~ "call route {Ecto.Schema, :schema, :raw} became {Ecto.Schema, :schema},"
    # embedded_schema is arity 1: no arity is guessed for a route that names none.
    assert embedded_schema =~ "{Ecto.Schema, :embedded_schema, arity, [0, ..., arity - 1]}"
    refute embedded_schema =~ ", 2, [0, 1]"
  end

  test "skip routes, arities and positional raw treatments" do
    config = [
      call_routes: [
        {Mixpanel, :track, 3, :skip},
        {Repo, :query, 2, :raw},
        {Ecto.Query, :where, [:expression, :raw]},
        {Ecto.Query, :select, 3, [:expression, :raw, :raw]},
        {Plain, :call, [:expression]}
      ]
    ]

    assert Mutare.convert(config) == %{
             raw_calls: [
               {Repo, :query, 2, [0, 1]},
               {Ecto.Query, :where, 2, [1]},
               {Ecto.Query, :select, 3, [1, 2]}
             ],
             skip_calls: [{Mixpanel, :track, 3}],
             warnings: [],
             notes: []
           }
  end

  test "a raw route with an arity lists every position, so the piped value stays as written" do
    config = [call_routes: [{Ecto.Query, :where, 3, :raw}, {Mod, :now, 0, :raw}]]

    assert Mutare.convert(config) == %{
             raw_calls: [{Ecto.Query, :where, 3, [0, 1, 2]}, {Mod, :now, 0}],
             skip_calls: [],
             warnings: [],
             notes: []
           }
  end

  test "treatments Juggernaut does not support are warnings naming the route" do
    config = [
      call_routes: [
        {Phoenix.Router, :get, :hosted},
        {Ecto.Query, :from, 2, [:raw, :pattern]},
        :junk
      ]
    ]

    result = Mutare.convert(config)

    assert result.raw_calls == []

    assert result.warnings == [
             "call route {Phoenix.Router, :get, :hosted} uses :hosted, which Juggernaut does not support; not converted",
             "call route {Ecto.Query, :from, 2, [:raw, :pattern]} uses :pattern, which Juggernaut does not support; not converted",
             "call route :junk is not a route; not converted"
           ]
  end

  test "other keys are reported once as not converted" do
    result = Mutare.convert(mutators: [:builtins], extensions: [], call_routes: [])

    assert result.warnings == [
             ".mutare.exs keys not converted (no Juggernaut equivalent): [:mutators, :extensions]"
           ]
  end

  test "a file that is not a keyword list converts nothing, with a warning" do
    assert Mutare.convert(%{call_routes: []}) == %{
             raw_calls: [],
             skip_calls: [],
             warnings: [
               ".mutare.exs is not a keyword list, nothing converted: %{call_routes: []}"
             ],
             notes: []
           }

    assert %{warnings: [_]} = Mutare.convert([1, 2])
  end

  test "parse/1 reports evaluation errors" do
    assert {:error, ".mutare.exs: could not evaluate: " <> _} = Mutare.parse("[call_routes: ")
  end
end
