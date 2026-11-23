defmodule Juggernaut.Operators.StringCall do
  @moduledoc """
  Renames a string call to its mirror (Mutare `string_call`): on `String`,
  `starts_with?`↔`ends_with?`, `upcase`↔`downcase`, `trim_leading`↔`trim_trailing`,
  `replace_prefix`↔`replace_suffix`, `replace_leading`↔`replace_trailing`,
  `pad_leading`↔`pad_trailing`, `first`↔`last`, `graphemes`↔`codepoints`; on `:string`,
  `uppercase`↔`lowercase`; on `:binary`, `first`↔`last`. `String.equivalent?(a, b)`
  becomes `a == b`.
  """

  use Juggernaut.Operator, name: :string_call

  alias Juggernaut.Mutator.Calls
  alias Juggernaut.Operators.Helpers

  @table Helpers.pairs([
           {[String],
            [
              starts_with?: :ends_with?,
              upcase: :downcase,
              trim_leading: :trim_trailing,
              replace_prefix: :replace_suffix,
              replace_leading: :replace_trailing,
              pad_leading: :pad_trailing,
              first: :last,
              graphemes: :codepoints
            ]},
           {[:string], [uppercase: :lowercase]},
           {[:binary], [first: :last]}
         ])

  @impl Juggernaut.Operator
  def mutate(node, ctx) do
    case Calls.resolve(node, ctx) do
      {:ok, %{module: String, fun: :equivalent?, args: [left, right]}} ->
        [{nil, {:==, [], [left, right]}}]

      _other ->
        Helpers.rename(node, ctx, @table)
    end
  end
end
