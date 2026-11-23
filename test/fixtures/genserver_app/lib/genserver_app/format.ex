defmodule GenserverApp.Format do
  @moduledoc """
  Pure functions reached from a test (`label/1`), from `setup_all` only (`banner/1`),
  from an `on_exit` callback only (`footer/1`), and from nothing (`unused/1`).
  """

  def label(n) when n > 0, do: "+" <> Integer.to_string(n)
  def label(n), do: Integer.to_string(n)

  def banner(title), do: "== " <> String.upcase(title) <> " =="

  def footer(count), do: "-- " <> Integer.to_string(count + 1) <> " --"

  def unused(x), do: x * 2
end
