defmodule PlainLib.Query do
  @moduledoc "A compile-time macro whose arguments are routed raw."

  defmacro where(field, value) do
    quote do: {unquote(field), unquote(value)}
  end
end
