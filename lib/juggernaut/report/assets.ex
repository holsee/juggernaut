defmodule Juggernaut.Report.Assets do
  @moduledoc """
  The dashboard's stylesheet and script (`Juggernaut.Report.Html`), kept as plain files
  next to this module (`assets/report.css`, `assets/report.js`) and read at compile time,
  so the page needs nothing at run time and the package ships them inside the beam.
  """

  @css_path Path.join(__DIR__, "assets/report.css")
  @js_path Path.join(__DIR__, "assets/report.js")

  @external_resource @css_path
  @external_resource @js_path

  @css File.read!(@css_path)
  @js File.read!(@js_path)

  @doc "The stylesheet."
  @spec css() :: String.t()
  def css, do: @css

  @doc "The script."
  @spec js() :: String.t()
  def js, do: @js
end
