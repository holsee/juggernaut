defmodule Juggernaut.Ignore.Directive do
  @moduledoc """
  One parsed ignore directive (`Juggernaut.Ignore`): its prefix, scope, the lines it
  covers (`first` for a line directive, `first..last` for a region, all for a file), its
  filter (`nil` for none, else `{family, label | nil}` items) and reason. `comment_column`
  is the column of the comment's `#`, from 1, as the parser gives it: it counts
  graphemes in strings, charlists and sigils, but code points in identifiers, unquoted
  atoms and keyword keys, so after a non-ASCII identifier whose graphemes are several
  code points (Indic, Thai, decomposed Latin) it is past the `#`.
  """

  @enforce_keys [:prefix, :scope, :comment_line]
  defstruct [
    :prefix,
    :scope,
    :comment_line,
    :comment_column,
    :first,
    :last,
    filter: nil,
    reason: ""
  ]

  @type t :: %__MODULE__{
          prefix: String.t(),
          scope: :line | :region | :file,
          comment_line: pos_integer(),
          comment_column: pos_integer() | nil,
          first: pos_integer() | nil,
          last: pos_integer() | nil,
          filter: nil | [{atom(), String.t() | nil}],
          reason: String.t()
        }
end
