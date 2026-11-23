defmodule PlainLib.Lookup do
  @moduledoc "Uses the raw-routed macro."

  import PlainLib.Query

  def adults, do: where(:age, 18 + 0)

  def minors(age), do: age < 18
end
