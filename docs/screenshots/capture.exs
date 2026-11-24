# Records real runs of the genserver_app fixture and renders every view of them into
# docs/screenshots/: text captures of each format, the analysis tasks, the HTML dashboard,
# and the HTML pages that docs/screenshots/capture.sh turns into PNGs.
#
#     bin/dev sh docs/screenshots/capture.sh
#
# Nothing here is invented: the first run is `mix juggernaut --full` on a git copy of
# test/fixtures/genserver_app (2 workers, seed 7) through Juggernaut.Engine, whose run
# events are kept as they happened (with their times) to draw the terminal; then a test is
# weakened and committed and a second run is made through `mix juggernaut`, so the
# history, the trends and `compare` hold two real runs.

alias Juggernaut.CLI
alias Juggernaut.CLI.Inputs
alias Juggernaut.Config
alias Juggernaut.Engine
alias Juggernaut.FixtureProject
alias Juggernaut.View
alias Juggernaut.View.Live
alias Juggernaut.View.Stream, as: EventStream

out = Path.expand(".", __DIR__)
root = FixtureProject.copy!("genserver_app", "capture_genserver_app", git: true)
env = %{"MIX_TEST_PARTITION" => System.get_env("MIX_TEST_PARTITION", "") <> "_capture"}
write = fn name, data -> File.write!(Path.join(out, name), data) end

# ------------------------------------------------------------------ the first run, recorded

{:ok, config} = Config.load(root, env)
t0 = System.monotonic_time(:millisecond)
parent = self()

request = %{
  root: root,
  env: env,
  config: config,
  lane: :gate,
  scope: %{kind: :full, ref: nil, files: []},
  argv: ~w(--full --workers 2 --seed 7),
  seed: 7,
  workers: 2,
  deps_path: Mix.Project.deps_path(),
  on_event: fn event -> send(parent, {:event, System.monotonic_time(:millisecond) - t0, event}) end
}

{:ok, run} = Engine.run(request)

events =
  Stream.repeatedly(fn ->
    receive do
      {:event, t_ms, event} -> {t_ms, event}
    after
      0 -> nil
    end
  end)
  |> Enum.take_while(& &1)

ctx = %{env: env, root: root, deps_path: Mix.Project.deps_path()}
{:ok, opts} = Inputs.view_options(ctx, run)

# ------------------------------------------------------------------ V1: every format

write.("human.txt", View.render(:human, run, opts))
write.("human.ansi", View.render(:human, run, %{opts | ansi: true}))
write.("agent.json", Jason.Formatter.pretty_print(IO.iodata_to_binary(View.render(:agent, run, opts))))
write.("mutation.json", Jason.Formatter.pretty_print(IO.iodata_to_binary(View.render(:json, run, opts))))
write.("summary.md", View.render(:markdown, run, opts))
write.("github.txt", View.render(:github, run, opts))

write.(
  "stream.ndjson",
  Enum.map(events, fn {t_ms, event} ->
    EventStream.lines(event, run.id, t_ms, %{opts | report: true})
  end)
)

feed = fn events, live_opts ->
  {writes, _live} =
    Enum.flat_map_reduce(events, Live.new(live_opts), fn {t_ms, event}, live ->
      Live.handle(live, event, t_ms)
    end)

  writes
end

non_tty = feed.(events, Map.to_list(opts))
write.("live-pipe.stderr.txt", for({:stderr, data} <- non_tty, do: data))
write.("live-pipe.stdout.txt", for({:stdout, data} <- non_tty, do: data))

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

tty_opts = Map.to_list(%{opts | ansi: true}) ++ [tty: true]
finished = screen.(feed.(events, tty_opts))

# Every survivor is printed as it is found; the capture keeps the last lines (the last
# survivors and the summary) and says how many came before.
finished =
  case length(finished) - 110 do
    cut when cut > 0 -> ["... #{cut} lines above (the earlier survivors)" | Enum.drop(finished, cut)]
    _all -> finished
  end
middle_at = Enum.find_index(events, &match?({_, {:mutant, _, %{status: :survived}}}, &1)) + 2
middle = screen.(feed.(Enum.take(events, middle_at), tty_opts))

agent_lines =
  :agent
  |> View.render(run, %{opts | per_page: 1})
  |> IO.iodata_to_binary()
  |> Jason.Formatter.pretty_print()
  |> String.split("\n")

write.(
  "terminal.html",
  page.("Juggernaut terminal views", [
    {"$ mix juggernaut --full --workers 2 --seed 7   (genserver_app, on a terminal, at the end of the run)",
     ["$ mix juggernaut --full --workers 2 --seed 7" | finished]},
    {"$ mix juggernaut --full --format agent --per-page 1   (one compact JSON line; pretty-printed here, first lines)",
     Enum.take(agent_lines, 70)}
  ])
)

write.(
  "live-progress.html",
  page.("Juggernaut live progress", [
    {"$ mix juggernaut --full   (during the run: a survivor printed as found, the progress line below)",
     ["$ mix juggernaut --full --workers 2 --seed 7" | middle]}
  ])
)

# ------------------------------------------------------------------ a second run

Mix.shell(Mix.Shell.Process)

drain = fn ->
  Stream.repeatedly(fn ->
    receive do
      {:mix_shell, _kind, [message]} -> message
    after
      0 -> nil
    end
  end)
  |> Enum.take_while(& &1)
end

# A greeter test loses one assertion and is committed, so the second run differs from the
# first for a reason the comparison shows.
test = Path.join(root, "test/genserver_app/greeter_test.exs")
File.write!(test, String.replace(File.read!(test), ~r/\n\s*assert [^\n]*\n/, "\n", global: false))
FixtureProject.git!(root, ["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qam", "weaken a greeter test"])

task_ctx = %{env: env, root: root, deps_path: Mix.Project.deps_path(), progress: fn _ -> :ok end}
second_code = CLI.run(Mix.Tasks.Juggernaut, ~w(--full --workers 2 --seed 7 --no-server), task_ctx)
_ = drain.()
IO.puts("second run: exit #{second_code}")

# ------------------------------------------------------------------ V2: the analysis tasks

{survivor, _result, _status} =
  run |> View.survivors(opts) |> Enum.find(fn {_m, _r, status} -> status == :survived end)

capture = fn task, argv ->
  code = CLI.run(task, argv, task_ctx)
  {"$ mix #{Mix.Task.task_name(task)} #{Enum.join(argv, " ")}   (exit #{code})", Enum.join(drain.(), "\n")}
end

shots = [
  {"v2-explain", Mix.Tasks.Juggernaut.Explain, [View.hash(survivor.id), "--run", "latest~1"]},
  {"v2-survivors", Mix.Tasks.Juggernaut.Survivors, ~w(--group-by module --per-page 6)},
  {"v2-history", Mix.Tasks.Juggernaut.History, []},
  {"v2-profile", Mix.Tasks.Juggernaut.Profile, ["latest~1"]},
  {"v2-compare", Mix.Tasks.Juggernaut.Compare, ~w(latest~1 latest)}
]

sections =
  for {name, task, argv} <- shots do
    {caption, text} = capture.(task, argv)
    File.write!(Path.join(out, name <> ".txt"), caption <> "\n" <> text <> "\n")
    {caption, String.split(text, "\n")}
  end

write.("v2-tasks.html", page.("Juggernaut analysis tasks", sections))

# ------------------------------------------------------------------ V3: the dashboard

target = Path.join(out, "v3-report.html")
0 = CLI.run(Mix.Tasks.Juggernaut.Report, ["--output", target], task_ctx)
_ = drain.()
# The inspector opens on the survivor furthest down its file, so the source view has to
# scroll to it.
{deepest, _result, _status} =
  run
  |> View.survivors(opts)
  |> Enum.filter(fn {_m, _r, status} -> status == :survived end)
  |> Enum.max_by(fn {mutant, _r, _s} -> Juggernaut.Mutant.line(mutant) end)

File.write!(Path.join(out, "inspector-id.txt"), View.hash(deepest.id))
IO.puts("wrote captures of run #{run.id} and the one after it to #{out}")
