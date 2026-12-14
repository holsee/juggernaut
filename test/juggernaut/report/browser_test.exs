defmodule Juggernaut.Report.BrowserTest do
  # Renders the page in headless chromium (in the dev image) and reads the DOM its script
  # built: the pages draw from the embedded data, so this is where the script is checked.
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Fixtures
  alias Juggernaut.Report.Data
  alias Juggernaut.Report.Html
  alias Juggernaut.Store.History

  @moduletag :chromium
  @moduletag :tmp

  setup %{tmp_dir: dir} do
    history =
      Enum.map([Fixtures.run(), Fixtures.later_run()], fn run ->
        run |> History.record() |> Jason.encode!() |> Jason.decode!()
      end)

    data =
      Data.build(%{
        run: Fixtures.later_run(),
        previous: Fixtures.run(),
        history: history,
        options: Juggernaut.View.options!(sources: Fixtures.sources())
      })

    path = Path.join(dir, "index.html")
    File.write!(path, Html.render(data))
    %{path: path}
  end

  # The DOM after the script ran, with the page that `suffix` (query and hash) selects.
  defp dom(path, suffix) do
    # Chromium logs D-Bus noise on stderr in a container; only the DOM (stdout) matters.
    args =
      ~w(--headless --no-sandbox --disable-gpu --virtual-time-budget=3000 --dump-dom) ++
        ["file://#{path}#{suffix}"]

    {out, 0} = System.cmd("sh", ["-c", ~s(exec chromium "$@" 2>/dev/null), "sh" | args])

    assert out =~ ~s(data-ready="true"), "the script did not finish"
    out
  end

  # A copy of the page that runs `js` once the report's own script has drawn it.
  defp driven(path, js) do
    copy = Path.join(Path.dirname(path), "driven.html")
    driver = "<script>\nsetTimeout(function () {\n#{js}\n}, 0);\n</script>\n</body>"
    File.write!(copy, String.replace(File.read!(path), "</body>", driver))
    copy
  end

  defp section(html, id) do
    [_, body] = Regex.run(~r{<section id="#{id}"[^>]*>(.*?)</section>}s, html)
    body
  end

  defp shown?(html, id), do: html =~ ~r{<section id="#{id}" class="page" aria-label="[^"]+">}

  test "the overview shows the verdict, the gate rules and the new survivors first", %{
    path: path
  } do
    html = dom(path, "")
    assert shown?(html, "overview")
    refute shown?(html, "codemap")

    overview = section(html, "overview")
    assert overview =~ ~s(<div class="verdict incomplete"><span class="dot"></span>incomplete)
    assert overview =~ "2 new since run 20261123T150102Z-7f3a"
    assert overview =~ ~s(<span class="chip fail"><i></i>failed</span>)
    assert overview =~ "20.0 s"
    # The mutants tile accounts for those no other tile counts.
    assert overview =~
             ~s(<div class="label">Mutants</div><div class="value">6</div><div class="sub">1 ignored · 1 not run</div>)

    # The run recorded the changed threshold; the core one comes from the configuration.
    assert overview =~ ~s(<div class="sub">configured now</div>)
    assert overview =~ "threshold 100 (configured now)"
    # HOL-597: the new ignore comments, and what they were compared with.
    assert overview =~ ~s(New ignores<span class="basis">since the base 1a2b3c4</span>)
    assert overview =~ "lib/demo/client.ex:130"
    # A history record without a value leaves a gap, and the caption says why.
    assert overview =~ "a gap is a run that did not record the value"

    # The survivors, new first, then (in their own card) the integration-only kill.
    linked =
      Regex.scan(~r{data-go="#inspector/([0-9a-f]+)"}, overview, capture: :all_but_first)

    assert linked == [["4be1c09"], ["9999999"], ["5c2d7e1"], ["91aa0e2"]]
  end

  test "the mutants tile counts unproven mutants with the others not scored", %{tmp_dir: dir} do
    run = Fixtures.unproven_run()
    options = Juggernaut.View.options!(sources: Fixtures.sources())
    path = Path.join(dir, "unproven.html")

    File.write!(
      path,
      Html.render(Data.build(%{run: run, previous: nil, history: [], options: options}))
    )

    assert section(dom(path, ""), "overview") =~
             ~s(<div class="label">Mutants</div><div class="value">8</div><div class="sub">1 ignored · 3 unproven</div>)
  end

  test "the kills only an integration test made are listed, and the inspector says so", %{
    path: path
  } do
    overview = path |> dom("") |> section("overview")
    assert overview =~ "1 by timeout · 1 only by integration tests"
    assert overview =~ "Killed only by integration tests (1)"
    assert overview =~ "counted as killed; every unit test passed with the mutant on"

    inspector = path |> dom("#inspector/91aa0e2") |> section("inspector")
    assert inspector =~ "<dt>Test lane</dt>"
    assert inspector =~ "integration only</span> every unit test passed with the mutant on"
  end

  test "a mutant opens in the inspector with its source and markers", %{path: path} do
    inspector = path |> dom("#inspector/4be1c09") |> section("inspector")

    assert inspector =~ ~s(<span class="id">Grant.check/2:relational:4be1c09</span>)
    assert inspector =~ ~s(<tr id="L41" class="cur">)
    assert inspector =~ "<mark>a &gt; b</mark>"
    assert inspector =~ ~s(<span class="del">-a &gt; b</span>)
    assert inspector =~ "mix juggernaut.check 4be1c09"
    assert inspector =~ ~s(data-id="91aa0e2")
    # The survivor's only test passed with the mutant on.
    assert inspector =~ ~s(<span class="chip killed"><i></i>passed</span>)
    refute inspector =~ ~s(<i></i>failed</span>)
  end

  test "a file selection reads as the tests it ran, not one whole file", %{path: path} do
    # B8b: the agent and human output counted the tests of a file selection, but the
    # inspector still called it "a whole test file".
    inspector = path |> dom("#inspector/91aa0e2") |> section("inspector")

    assert inspector =~ "<dt>Selection</dt><dd>file: every test of the test file"
    assert inspector =~ "tests of other files"
    refute inspector =~ "whole test file"
    # The killing test is still named in full.
    assert inspector =~
             ~s(<dt>Killed by</dt><dd><span class="mono">test/demo/grant_test.exs:12</span>)

    assert inspector =~ "test case at line 12"
  end

  test "tests a loop defines on one line keep their names in the inspector", %{tmp_dir: dir} do
    # Both tests share the id test/demo/loop_test.exs:10; `refuses b` killed the mutant.
    data =
      Data.build(%{
        run: Fixtures.loop_run(),
        previous: nil,
        history: [],
        options: Juggernaut.View.options!(sources: Fixtures.sources())
      })

    path = Path.join(dir, "loop.html")
    File.write!(path, Html.render(data))
    inspector = path |> dom("#inspector/4be1c09") |> section("inspector")

    assert inspector =~
             ~s(<dt>Killed by</dt><dd><span class="mono">test/demo/loop_test.exs:10</span><div class="sub">test refuses b</div>)

    assert inspector =~ ~s(<div class="sub">test refuses a</div>)
    # One row per test: the passing one and the killer.
    assert length(Regex.scan(~r{<div class="sub">test refuses a</div>}, inspector)) == 1
    assert length(Regex.scan(~r{<div class="sub">test refuses b</div>}, inspector)) == 2
  end

  test "the diff wraps a long line instead of cutting it at the pane's width", %{tmp_dir: dir} do
    run = Fixtures.later_run()
    id = "Grant.check/2:relational:4be1c09"
    long = String.duplicate("a_long_argument, ", 30)
    mutants = Enum.map(run.mutants, &long_diff(&1, id, long))

    data =
      Data.build(%{
        run: %{run | mutants: mutants},
        previous: nil,
        history: [],
        options: Juggernaut.View.options!(sources: Fixtures.sources())
      })

    path = Path.join(dir, "long.html")
    File.write!(path, Html.render(data))

    driver = """
    setTimeout(function () {
      var pre = document.querySelector("#inspector pre.diff");
      document.body.setAttribute("data-fit", pre.scrollWidth <= pre.clientWidth ? "yes" : "no");
    }, 500);
    """

    html = path |> driven(driver) |> dom("#inspector/4be1c09")
    assert html =~ ~s(data-fit="yes")
    assert html =~ "a_long_argument, a_long_argument,"
  end

  defp long_diff(%{id: id} = mutant, id, long),
    do: %{mutant | diff: "@@ -41 +41 @@\n-f(#{long}a > b)\n+f(#{long}a >= b)\n"}

  defp long_diff(mutant, _id, _long), do: mutant

  test "a line with many mutants keeps its code next to the markers", %{tmp_dir: dir} do
    # Twenty mutants on one line once made the marker column twenty dots wide, which
    # pushed every line of the file far to the right.
    run = Fixtures.later_run()
    relational = Enum.find(run.mutants, &(&1.id == "Grant.check/2:relational:4be1c09"))

    clones =
      for n <- 1..20 do
        hash = n |> Integer.to_string() |> String.pad_leading(7, "0")
        %{relational | id: "Grant.check/2:relational:" <> hash, key: "crowd-#{n}"}
      end

    results =
      Enum.reduce(clones, run.results, fn clone, acc ->
        Map.put(acc, clone.id, %{acc[relational.id] | mutant_id: clone.id})
      end)

    crowded = %{run | mutants: run.mutants ++ clones, results: results}

    data =
      Data.build(%{
        run: crowded,
        previous: Fixtures.run(),
        history: [],
        options: Juggernaut.View.options!(sources: Fixtures.sources())
      })

    path = Path.join(dir, "crowded.html")
    File.write!(path, Html.render(data))

    driver = """
    setTimeout(function () {
      var cur = document.querySelector("#inspector .src tr.cur");
      var marks = cur.querySelector("td.mk .marks");
      var gap = cur.lastChild.getBoundingClientRect().left - marks.getBoundingClientRect().left;
      document.body.setAttribute("data-gap", Math.round(gap));
      document.body.setAttribute("data-dots", marks.querySelectorAll(".sdot").length);
    }, 500);
    """

    html = path |> driven(driver) |> dom("#inspector/4be1c09")
    [_, gap] = Regex.run(~r{data-gap="(-?\d+)"}, html)
    [_, dots] = Regex.run(~r{data-dots="(\d+)"}, html)
    # A few dots, the selected one among them, then a count of the rest.
    assert String.to_integer(dots) <= 6
    assert html =~ ~r{<span class="more" data-tip="16 more mutants on this line[^"]*">\+16</span>}
    assert String.to_integer(gap) < 110
    assert html =~ ~r{class="sdot [a-z_]+ sel" data-id="4be1c09"}
  end

  test "the source view opens scrolled to the mutant's line", %{path: path} do
    driver = """
    setTimeout(function () {
      var box = document.querySelector("#inspector .src");
      var cur = document.querySelector("#inspector .src tr.cur");
      var top = cur.getBoundingClientRect().top - box.getBoundingClientRect().top;
      document.body.setAttribute("data-src", box.scrollTop + ":" + Math.round(top) + ":" + box.clientHeight);
    }, 500);
    """

    html = path |> driven(driver) |> dom("#inspector/5c2d7e1")
    [_, scroll, top, height] = Regex.run(~r{data-src="(\d+):(-?\d+):(\d+)"}, html)

    {scroll, top, height} =
      {String.to_integer(scroll), String.to_integer(top), String.to_integer(height)}

    # Line 122 of client.ex is far below the box's first screen: the box scrolled, and the
    # line sits inside it.
    assert scroll > 0
    assert top >= 0 and top < height
  end

  test "the code map links functions to the inspector, filtered", %{path: path} do
    codemap = path |> dom("#codemap") |> section("codemap")
    assert codemap =~ ~s(data-go="#inspector?fn=Demo.Client.retry%2F2")
    assert codemap =~ ~s(class="fn d5")

    inspector = path |> dom("#inspector?fn=Demo.Client.retry%2F2") |> section("inspector")
    assert inspector =~ "1 of 6"
    assert inspector =~ "function Demo.Client.retry/2"
    assert inspector =~ ~s(<span class="id">Client.retry/2:return_value:5c2d7e1</span>)
  end

  test "a code map link replaces the inspector filters the viewer set before", %{path: path} do
    # The viewer picks another file and types a search, then follows a function link.
    driver = """
    var s = document.getElementById("f-file");
    s.value = "lib/demo/grant.ex";
    s.dispatchEvent(new Event("change", {bubbles: true}));
    var q = document.getElementById("f-q");
    q.value = "nothing matches this";
    q.dispatchEvent(new Event("input", {bubbles: true}));
    location.hash = "#inspector?fn=Demo.Client.retry%2F2";
    """

    inspector = path |> driven(driver) |> dom("#inspector") |> section("inspector")
    assert inspector =~ "1 of 6"
    assert inspector =~ ~s(<span class="id">Client.retry/2:return_value:5c2d7e1</span>)
    refute inspector =~ "no mutant matches"
  end

  test "a malformed mutant link still draws the inspector", %{path: path} do
    html = dom(path, "#inspector/%E0")
    assert shown?(html, "inspector")
    # Nothing is named, so the inspector selects its first survivor, as on a bare #inspector.
    inspector = section(html, "inspector")
    assert inspector =~ "6 of 6"
    assert inspector =~ ~s(<span class="id">Client.backoff/1:integer:9999999</span>)
  end

  test "the tests and performance pages draw their tables and charts", %{path: path} do
    tests = path |> dom("#tests") |> section("tests")
    assert tests =~ "Tests that never kill"
    assert tests =~ "test/demo/client_test.exs:88"
    assert tests =~ "Slow killers"
    assert tests =~ ~s(href="#inspector/0a91c3e">Client.backoff/1:integer:0a91c3e</a>)
    refute tests =~ "Sole killers"

    perf = path |> dom("#performance") |> section("performance")
    assert perf =~ "Phase clocks over runs"
    assert perf =~ "an empty column is a run that did not record the phase"
    assert length(Regex.scan(~r{<rect class="col}, perf)) >= 8
  end

  test "a forced theme is applied", %{path: path} do
    assert dom(path, "?theme=dark") =~ ~s(<html lang="en" data-theme="dark">)
    assert dom(path, "?theme=light#tests") =~ ~s(<html lang="en" data-theme="light">)
  end
end
