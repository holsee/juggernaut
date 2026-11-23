# Renders the V1 views of the fixture run (test/support/fixtures.ex) into docs/screenshots/:
# text captures of every format, and terminal.html / live-progress.html, which
# docs/screenshots/capture.sh turns into PNGs with headless chromium.
#
#     bin/dev sh docs/screenshots/capture.sh
#
# The fixture run is invented data (DESIGN.md §14.1), not a measurement.

alias Juggernaut.Fixtures
alias Juggernaut.View
alias Juggernaut.View.Live
alias Juggernaut.View.Stream, as: EventStream

out = Path.expand(".", __DIR__)
run = Fixtures.run()
opts = [sources: Fixtures.sources(), test_files: Fixtures.test_files()]
write = fn name, data -> File.write!(Path.join(out, name), data) end

# A minimal terminal: "\r\e[2K" clears the current line, "\n" ends it. SGR codes are kept.
screen = fn writes ->
  writes
  |> Enum.map(fn {_device, data} -> IO.iodata_to_binary(data) end)
  |> Enum.join()
  |> String.split(~r/(\r\e\[2K|\n)/, include_captures: true)
  |> Enum.reduce({[], ""}, fn
    "\r\e[2K", {lines, _current} -> {lines, ""}
    "\n", {lines, current} -> {[current | lines], ""}
    text, {lines, current} -> {lines, current <> text}
  end)
  |> then(fn {lines, current} -> Enum.reverse(lines) ++ [current] end)
end

feed = fn events, live_opts ->
  {writes, _live} =
    Enum.flat_map_reduce(events, Live.new(live_opts), fn {t_ms, event}, live ->
      Live.handle(live, event, t_ms)
    end)

  writes
end

escape = fn text ->
  text |> String.replace("&", "&amp;") |> String.replace("<", "&lt;") |> String.replace(">", "&gt;")
end

classes = %{
  "1" => "b",
  "2" => "f",
  "31" => "red",
  "32" => "green",
  "33" => "yellow",
  "35" => "magenta",
  "36" => "cyan"
}

ansi_to_html = fn line ->
  ~r/\e\[(\d+)m/
  |> Regex.split(line, include_captures: true)
  |> Enum.reduce({"", []}, fn piece, {html, open} ->
    case Regex.run(~r/\A\e\[(\d+)m\z/, piece) do
      [_, "0"] -> {html <> String.duplicate("</span>", length(open)), []}
      [_, code] -> {html <> ~s(<span class="#{classes[code]}">), [code | open]}
      nil -> {html <> escape.(piece), open}
    end
  end)
  |> then(fn {html, open} -> html <> String.duplicate("</span>", length(open)) end)
end

page = fn title, sections ->
  body =
    Enum.map_join(sections, "\n", fn {caption, lines} ->
      ~s(<figure><figcaption>#{escape.(caption)}</figcaption><pre>) <>
        Enum.map_join(lines, "\n", ansi_to_html) <> "</pre></figure>"
    end)

  """
  <!doctype html>
  <html><head><meta charset="utf-8"><title>#{title}</title>
  <style>
    body { margin: 0; padding: 24px; background: #1e1f22; font-family: system-ui, sans-serif; }
    figure { margin: 0 0 24px; }
    figcaption { color: #9aa0a6; font-size: 13px; margin-bottom: 6px; }
    pre { margin: 0; padding: 16px 18px; background: #0d0e10; color: #d7dae0; border-radius: 8px;
          font: 13px/1.45 "DejaVu Sans Mono", "Liberation Mono", monospace; white-space: pre; }
    .b { font-weight: bold; } .f { opacity: 0.6; }
    .red { color: #ff6b6b; } .green { color: #69db7c; } .yellow { color: #ffd43b; }
    .magenta { color: #da77f2; } .cyan { color: #66d9e8; }
  </style></head><body>
  #{body}
  </body></html>
  """
end

events = Fixtures.events(run)

# Text captures of every format.
write.("human.txt", View.render(:human, run, opts))
write.("human.ansi", View.render(:human, run, Keyword.put(opts, :ansi, true)))
write.("agent.json", Jason.Formatter.pretty_print(IO.iodata_to_binary(View.render(:agent, run, opts))))
write.("mutation.json", Jason.Formatter.pretty_print(IO.iodata_to_binary(View.render(:json, run, opts))))
write.("summary.md", View.render(:markdown, run, opts))
write.("github.txt", View.render(:github, run, opts))

write.(
  "stream.ndjson",
  Enum.map(events, fn {t_ms, event} -> EventStream.lines(event, run.id, t_ms, Keyword.put(opts, :report, true)) end)
)

non_tty = feed.(events, opts)
write.("live-pipe.stderr.txt", for({:stderr, data} <- non_tty, do: data))
write.("live-pipe.stdout.txt", for({:stdout, data} <- non_tty, do: data))

# The terminal at the end of the run, and in the middle of it (after the first survivor).
tty_opts = opts ++ [tty: true, ansi: true]
finished = screen.(feed.(events, tty_opts))
middle_at = Enum.find_index(events, &match?({_, {:mutant, _, %{status: :survived}}}, &1)) + 2
middle = screen.(feed.(Enum.take(events, middle_at), tty_opts))

agent_lines =
  run
  |> then(&View.render(:agent, &1, Keyword.put(opts, :per_page, 1)))
  |> IO.iodata_to_binary()
  |> Jason.Formatter.pretty_print()
  |> String.split("\n")

write.(
  "terminal.html",
  page.("Juggernaut terminal views", [
    {"$ mix juggernaut   (on a terminal, at the end of the run)", ["$ mix juggernaut" | finished]},
    {"$ mix juggernaut --format agent --per-page 1   (one compact JSON line; pretty-printed here for reading, first lines)",
     Enum.take(agent_lines, 60)}
  ])
)

write.(
  "live-progress.html",
  page.("Juggernaut live progress", [
    {"$ mix juggernaut   (during the run: a survivor printed as found, the progress line below)",
     ["$ mix juggernaut" | middle]}
  ])
)

IO.puts("wrote captures to #{out}")
