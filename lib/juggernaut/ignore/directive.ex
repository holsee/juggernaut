defmodule Juggernaut.Ignore.Directive do
  @moduledoc """
  One parsed ignore directive (`Juggernaut.Ignore`): its prefix, scope, the lines it
  covers (`first` for a line directive, `first..last` for a region, all for a file), its
  filter (`nil` for none, else `{family, label | nil}` items) and reason.
  """

  @enforce_keys [:prefix, :scope, :comment_line]
  defstruct [:prefix, :scope, :comment_line, :first, :last, filter: nil, reason: ""]

  @type t :: %__MODULE__{
          prefix: String.t(),
          scope: :line | :region | :file,
          comment_line: pos_integer(),
          first: pos_integer() | nil,
          last: pos_integer() | nil,
          filter: nil | [{atom(), String.t() | nil}],
          reason: String.t()
        }
end
