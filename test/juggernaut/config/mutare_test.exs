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

  test "converts notbot's three Ecto routes to raw_calls" do
    assert {:ok, config} = Mutare.parse(@notbot)

    assert Mutare.convert(config) == %{
             raw_calls: [
               {Ecto.Query, :from},
               {Ecto.Schema, :schema},
               {Ecto.Schema, :embedded_schema}
             ],
             skip_calls: [],
             warnings: []
           }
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
               {Repo, :query, 2},
               {Ecto.Query, :where, 2, [1]},
               {Ecto.Query, :select, 3, [1, 2]}
             ],
             skip_calls: [{Mixpanel, :track, 3}],
             warnings: []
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
    assert %{raw_calls: [], warnings: [warning]} = Mutare.convert(%{call_routes: []})
    assert warning =~ "not a keyword list"
    assert %{warnings: [_]} = Mutare.convert([1, 2])
  end

  test "parse/1 reports evaluation errors" do
    assert {:error, ".mutare.exs: could not evaluate: " <> _} = Mutare.parse("[call_routes: ")
  end
end
