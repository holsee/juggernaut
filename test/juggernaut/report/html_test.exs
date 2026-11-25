defmodule Juggernaut.Report.HtmlTest do
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Fixtures
  alias Juggernaut.Report.Data
  alias Juggernaut.Report.Html
  alias Juggernaut.Store.History

  defp data(run \\ Fixtures.run(), sources \\ Fixtures.sources(), history \\ nil) do
    Data.build(%{
      run: run,
      previous: nil,
      history: history || [run |> History.record() |> Jason.encode!() |> Jason.decode!()],
      options: Juggernaut.View.options!(sources: sources)
    })
  end

  defp page(data), do: data |> Html.render() |> IO.iodata_to_binary()

  defp embedded(html) do
    [_, json] =
      Regex.run(~r{<script type="application/json" id="juggernaut-data">(.*?)</script>}s, html)

    Jason.decode!(json)
  end

  test "one document with every page by id, inline styles and script" do
    html = page(data())

    assert html =~ ~r/\A<!doctype html>/
    assert html =~ "<title>Juggernaut · 20261123T150102Z-7f3a</title>"

    for id <- ~w(overview codemap inspector tests performance) do
      assert html =~ ~s(<section id="#{id}" class="page")
      assert html =~ ~s(<a href="##{id}" data-page="#{id}">)
    end

    assert Html.pages() == ~w(overview codemap inspector tests performance)
    assert html =~ "<style>\n:root {"
    assert html =~ "prefers-color-scheme: dark"
    assert html =~ ~s[JSON.parse(document.getElementById("juggernaut-data").textContent)]
    refute html =~ ~r/<(link|img|iframe)\b/
    refute html =~ ~r/<script[^>]+src=/
  end

  test "makes no network references and forbids requests" do
    html = page(data())

    refute html =~ "http://"
    refute html =~ "https://"
    refute html =~ ~r{["'(]//[a-z]}

    assert html =~
             ~s(content="default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline';)
  end

  test "the embedded data decodes to the document" do
    data = data()
    assert embedded(page(data)) == data |> Jason.encode!() |> Jason.decode!()
  end

  test "text in the data cannot end the script element" do
    sources =
      Map.put(Fixtures.sources(), "lib/demo/grant.ex", "x = \"</script><!--<script>\" & 'é'\n")

    html = page(data(Fixtures.run(), sources))

    assert length(String.split(html, "</script>")) == 3
    refute html =~ "<!--<script>"

    assert embedded(html)["sources"]["lib/demo/grant.ex"] ==
             "x = \"</script><!--<script>\" & 'é'\n"
  end

  test "invalid UTF-8 is replaced rather than failing the page" do
    sources = Map.put(Fixtures.sources(), "lib/demo/grant.ex", <<"ok ", 255, "\n">>)

    assert embedded(page(data(Fixtures.run(), sources)))["sources"]["lib/demo/grant.ex"] ==
             "ok �\n"
  end

  test "the run id is escaped in the title and header" do
    html = page(%{data() | run: %{data().run | id: "<b>&"}})
    assert html =~ "<title>Juggernaut · &lt;b&gt;&amp;</title>"
    assert html =~ ~s(<span class="run">run &lt;b&gt;&amp;</span>)
  end

  test "works with fifty runs in the history" do
    history =
      for n <- 1..50 do
        Fixtures.run(id: "20261101T0000#{String.pad_leading("#{n}", 2, "0")}Z-0001")
        |> History.record()
        |> Jason.encode!()
        |> Jason.decode!()
      end

    doc = embedded(page(data(Fixtures.run(), Fixtures.sources(), history)))
    assert length(doc["trends"]) == 50
    assert length(doc["performance"]["phase_history"]["runs"]) == 50
  end

  test "escape/1" do
    assert Html.escape(~s(<a href="x">&</a>)) == "&lt;a href=&quot;x&quot;&gt;&amp;&lt;/a&gt;"
  end
end
