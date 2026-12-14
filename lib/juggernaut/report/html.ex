defmodule Juggernaut.Report.Html do
  @moduledoc """
  The dashboard page (`mix juggernaut.report`, design notes §11): one HTML file holding its
  styles, its script and its data (`Juggernaut.Report.Data`) inline. A Content Security
  Policy forbids every network request, so the page works offline and leaks nothing.

  The data sits in `<script type="application/json" id="juggernaut-data">`, encoded so
  that no text inside it can end the element: Jason's `:html_safe` escape (`/` as `\\/`)
  plus every `<` as `\\u003c` (deps:jason).

  Pages, each a `<section>` by id: `overview`, `codemap`, `inspector`, `tests`,
  `performance`. The location hash picks one (`#inspector/<hash>` opens a mutant);
  `?theme=light|dark` forces a theme, otherwise the viewer's preference applies.
  """

  alias Juggernaut.Report.Assets
  alias Juggernaut.View.JSON

  @pages [
    {"overview", "Overview"},
    {"codemap", "Code map"},
    {"inspector", "Mutants"},
    {"tests", "Tests"},
    {"performance", "Performance"}
  ]

  @csp "default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; " <>
         "img-src data:; base-uri 'none'; form-action 'none'"

  @doc "The page ids, in navigation order."
  @spec pages() :: [String.t()]
  def pages, do: Enum.map(@pages, &elem(&1, 0))

  @doc "The page for the data document `data`."
  @spec render(map()) :: iodata()
  def render(%{run: %{id: run_id}} = data) do
    [
      "<!doctype html>\n<html lang=\"en\">\n<head>\n<meta charset=\"utf-8\">\n",
      ~s(<meta name="viewport" content="width=device-width, initial-scale=1">\n),
      ~s(<meta http-equiv="Content-Security-Policy" content="#{@csp}">\n),
      ~s(<meta name="color-scheme" content="light dark">\n),
      "<title>Juggernaut · ",
      escape(run_id),
      "</title>\n<style>\n",
      Assets.css(),
      "</style>\n</head>\n<body>\n",
      header(run_id),
      unfinished(data[:unfinished_run]),
      "<main id=\"main\">\n",
      Enum.map(@pages, &section/1),
      "</main>\n",
      ~s(<div id="tip" class="tip" role="tooltip" hidden></div>\n),
      ~s(<noscript><p class="noscript">This report draws its pages with JavaScript. ),
      ~s(The data is in the <code>juggernaut-data</code> element of this file.</p></noscript>\n),
      ~s(<script type="application/json" id="juggernaut-data">),
      encode(data),
      "</script>\n<script>\n",
      Assets.js(),
      "</script>\n</body>\n</html>\n"
    ]
  end

  defp header(run_id) do
    [
      ~s(<header class="top">\n<div class="brand"><span class="mark" aria-hidden="true"></span>),
      ~s(<span class="name">Juggernaut</span><span class="run">run ),
      escape(run_id),
      "</span></div>\n",
      ~s(<nav class="tabs" aria-label="Pages">),
      Enum.map(@pages, fn {id, label} ->
        ~s(<a href="##{id}" data-page="#{id}">#{label}</a>)
      end),
      "</nav>\n",
      ~s(<button type="button" id="theme" class="theme" aria-label="Theme">Auto</button>\n),
      "</header>\n"
    ]
  end

  # Above every page, and there without JavaScript too.
  defp unfinished(nil), do: []

  defp unfinished(%{message: message}) do
    {first, rest} = String.split_at(message, 1)
    [~s(<p class="unfinished" role="note">), escape(String.upcase(first) <> rest), ".</p>\n"]
  end

  defp section({id, label}) do
    ~s(<section id="#{id}" class="page" aria-label="#{label}" hidden></section>\n)
  end

  @doc """
  `data` as JSON that is safe inside a `<script>` element: invalid UTF-8 replaced, `/`
  escaped and every `<` written as `\\u003c`. It decodes to the same document.
  """
  @spec encode(term()) :: String.t()
  def encode(data) do
    data
    |> JSON.scrub()
    |> Jason.encode!(escape: :html_safe)
    |> String.replace("<", "\\u003c")
  end

  @doc "Escapes text for HTML element content and attribute values."
  @spec escape(String.t()) :: String.t()
  def escape(text) do
    text
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
    |> String.replace("\"", "&quot;")
  end
end
