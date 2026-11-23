# Writes the V3 dashboard of the fixture runs to docs/screenshots/v3-report.html through
# `mix juggernaut.report`, over a temporary project holding the two fixture runs
# (test/support/fixtures.ex) after the records of test/fixtures/history/runs.ndjson, so the
# trends have several points. docs/screenshots/capture.sh turns the page into PNGs.
#
#     bin/dev sh docs/screenshots/capture.sh
#
# The fixture runs and history are invented data (DESIGN.md §14.1), not measurements.

alias Juggernaut.CLI
alias Juggernaut.Fixtures
alias Juggernaut.Store
alias Juggernaut.Store.History
alias Juggernaut.Store.Layout
alias Juggernaut.Store.Runs

out = Path.expand(".", __DIR__)
project = Path.join(System.tmp_dir!(), "juggernaut-v3-capture-#{System.unique_integer([:positive])}")

write = fn root, file, text ->
  path = Path.join(root, file)
  File.mkdir_p!(Path.dirname(path))
  File.write!(path, text)
end

for {file, text} <- Fixtures.sources(), do: write.(project, file, text)
for file <- Fixtures.test_files(), do: write.(project, file, "")

root = Store.root(project)
{:ok, :created} = Layout.ensure(root)
write.(root, "history/runs.ndjson", File.read!("test/fixtures/history/runs.ndjson"))

for run <- [Fixtures.run(), Fixtures.later_run()] do
  :ok = Runs.write(root, run)
  :ok = History.append(root, run)
end

Mix.shell(Mix.Shell.Process)
target = Path.join(out, "v3-report.html")
0 = CLI.run(Mix.Tasks.Juggernaut.Report, ["--output", target], %{env: %{}, root: project})
File.rm_rf!(project)
IO.puts("wrote #{target}")
