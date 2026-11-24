# Runs the V2 analysis tasks (explain, survivors, history, profile, compare) through
# Juggernaut.CLI against a temporary project holding the two fixture runs
# (test/support/fixtures.ex) and notbot's Mutare report (test/fixtures/mte), and writes
# their output to docs/screenshots/v2-*.txt and v2-tasks.html, which
# docs/screenshots/capture.sh turns into a PNG.
#
#     bin/dev sh docs/screenshots/capture.sh
#
# The fixture runs are invented data (DESIGN.md §14.1), not measurements.

alias Juggernaut.CLI
alias Juggernaut.Fixtures
alias Juggernaut.Store
alias Juggernaut.Store.History
alias Juggernaut.Store.Layout
alias Juggernaut.Store.Runs

out = Path.expand(".", __DIR__)
project = Path.join(System.tmp_dir!(), "juggernaut-v2-capture-#{System.unique_integer([:positive])}")

write = fn root, file, text ->
  path = Path.join(root, file)
  File.mkdir_p!(Path.dirname(path))
  File.write!(path, text)
end

for {file, text} <- Fixtures.sources(), do: write.(project, file, text)
for file <- Fixtures.test_files(), do: write.(project, file, "")
File.cp!("test/fixtures/mte/notbot-mutare.json", Path.join(project, "mutation.json"))

root = Store.root(project)
{:ok, :created} = Layout.ensure(root)

for run <- [Fixtures.run(), Fixtures.later_run()] do
  :ok = Runs.write(root, run)
  :ok = History.append(root, run)
end

Mix.shell(Mix.Shell.Process)

capture = fn task, argv, ansi ->
  code = CLI.run(task, argv, %{env: %{}, root: project, ansi: ansi})

  lines =
    Stream.repeatedly(fn ->
      receive do
        {:mix_shell, _kind, [message]} -> message
      after
        0 -> nil
      end
    end)
    |> Enum.take_while(& &1)

  {"$ mix #{Mix.Task.task_name(task)} #{Enum.join(argv, " ")}   (exit #{code})", Enum.join(lines, "\n")}
end

shots = [
  {"v2-explain", Mix.Tasks.Juggernaut.Explain, ~w(4be1c09 --run latest~1)},
  {"v2-survivors", Mix.Tasks.Juggernaut.Survivors, ~w(--group-by operator --per-page 2)},
  {"v2-history", Mix.Tasks.Juggernaut.History, []},
  {"v2-profile", Mix.Tasks.Juggernaut.Profile, ["latest~1"]},
  {"v2-compare", Mix.Tasks.Juggernaut.Compare, ~w(latest~1 latest)},
  {"v2-compare-mutare", Mix.Tasks.Juggernaut.Compare, ~w(latest --mutare mutation.json)}
]

sections =
  for {name, task, argv} <- shots do
    {caption, text} = capture.(task, argv, false)
    File.write!(Path.join(out, name <> ".txt"), caption <> "\n" <> text <> "\n")
    {caption, text}
  end

# The history fixture, with skipped lines, for the trends.
history = "test/fixtures/history/runs.ndjson" |> File.read!() |> History.parse()
trends = :human |> Juggernaut.View.History.render(history, []) |> IO.iodata_to_binary()
File.write!(Path.join(out, "v2-history-fixture.txt"), trends)

escape = fn text ->
  text |> String.replace("&", "&amp;") |> String.replace("<", "&lt;") |> String.replace(">", "&gt;")
end

figures =
  Enum.map_join(
    sections ++ [{"Juggernaut.View.History over test/fixtures/history/runs.ndjson", trends}],
    "\n",
    fn {caption, text} ->
      ~s(<figure><figcaption>#{escape.(caption)}</figcaption><pre>#{escape.(text)}</pre></figure>)
    end
  )

File.write!(Path.join(out, "v2-tasks.html"), """
<!doctype html>
<html><head><meta charset="utf-8"><title>Juggernaut analysis tasks</title>
<style>
  body { margin: 0; padding: 24px; background: #1e1f22; font-family: system-ui, sans-serif; }
  figure { margin: 0 0 24px; }
  figcaption { color: #9aa0a6; font-size: 13px; margin-bottom: 6px; }
  pre { margin: 0; padding: 16px 18px; background: #0d0e10; color: #d7dae0; border-radius: 8px;
        font: 13px/1.45 "DejaVu Sans Mono", "Liberation Mono", monospace; white-space: pre; }
</style></head><body>
#{figures}
</body></html>
""")

File.rm_rf!(project)
IO.puts("wrote V2 captures to #{out}")
