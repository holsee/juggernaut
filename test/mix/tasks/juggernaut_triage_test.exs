defmodule Mix.Tasks.JuggernautTriageTest do
  # Mix.shell/1 is global, so these tests run serially.
  use Juggernaut.UnitCase, async: false

  alias Juggernaut.CLI
  alias Juggernaut.Fixtures
  alias Juggernaut.Mutator
  alias Juggernaut.Store
  alias Juggernaut.Store.Layout
  alias Juggernaut.Store.Runs
  alias Juggernaut.Triage
  alias Mix.Tasks.Juggernaut.Triage, as: Task

  @moduletag :tmp

  @grant """
  defmodule Demo.Grant do
    def check(a, b), do: a > b
  end
  """

  @client """
  defmodule Demo.Client do
    def backoff(n), do: n + 1
  end
  """

  # The fixture run, its mutants on the two claimed lines named as the mutator names them
  # in the files written here.
  defp run do
    keys = %{
      "Grant.check/2:relational:4be1c09" => key("lib/demo/grant.ex", @grant, :relational),
      "Client.backoff/1:integer:0a91c3e" => key("lib/demo/client.ex", @client, :integer)
    }

    run = Fixtures.run()
    %{run | mutants: Enum.map(run.mutants, &%{&1 | key: Map.get(keys, &1.id, &1.key)})}
  end

  defp key(file, source, operator) do
    {:ok, %{mutants: mutants}} = Mutator.mutate(file, source, Mutator.default_opts())
    Enum.find(mutants, &(&1.operator == operator)).key
  end

  setup %{tmp_dir: dir} do
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(Mix.Shell.IO) end)
    File.mkdir_p!(Path.join(dir, "lib/demo"))
    File.write!(Path.join(dir, "lib/demo/grant.ex"), @grant)
    File.write!(Path.join(dir, "lib/demo/client.ex"), @client)
    store = Store.root(dir)
    {:ok, _layout} = Layout.ensure(store)
    :ok = Runs.write(store, run())
    %{ctx: %{env: %{"JUGGERNAUT_ACTOR" => "agent:builder-3"}, root: dir}}
  end

  defp lines(kind) do
    receive do
      {:mix_shell, ^kind, [message]} -> [message | lines(kind)]
    after
      0 -> []
    end
  end

  defp entries(root) do
    {:ok, triage} = Triage.read(root)
    triage.entries
  end

  test "a claim on a non-core mutant is recorded with its reason and actor", %{ctx: ctx} do
    argv = ["0a91c3e", "--equivalent", "--reason", "the cap is never reached"]
    assert CLI.run(Task, argv, ctx) == 0

    assert lines(:info) == [
             "claimed Client.backoff/1:integer:0a91c3e equivalent: the cap is never reached"
           ]

    assert [entry] = entries(ctx.root)
    assert entry["id"] == "Client.backoff/1:integer:0a91c3e"
    assert entry["by"] == "agent:builder-3"
    assert entry["core"] == false
    assert entry["ack"] == nil
    assert is_binary(entry["function_hash"])
  end

  test "a claim after a run that was killed says which run its mutant is of", %{ctx: ctx} do
    killed = "20261125T090000Z-dead"
    File.write!(Layout.started_file(Store.root(ctx.root), killed), "{}")
    assert CLI.run(Task, ["0a91c3e", "--equivalent", "--reason", "same"], ctx) == 0
    assert [warning] = lines(:error)
    assert warning =~ "warning: the latest run, #{killed} "
    assert warning =~ "used here is run #{Fixtures.run().id}"

    assert CLI.run(Task, ["--list"], ctx) == 0
    assert lines(:error) == []
  end

  test "a claim on core code says it needs a human's ack", %{ctx: ctx} do
    assert CLI.run(Task, ["4be1c09", "--equivalent", "--reason", "same"], ctx) == 0
    assert [_claimed, hint] = lines(:info)
    assert hint =~ "mix juggernaut.triage --ack 4be1c09 --as NAME"
  end

  test "an agent cannot acknowledge; a human can", %{ctx: ctx} do
    assert CLI.run(Task, ["4be1c09", "--equivalent", "--reason", "same"], ctx) == 0
    _ = lines(:info)

    assert CLI.run(Task, ["--ack", "4be1c09", "--as", "holsee"], ctx) == 2
    assert ["error: an acknowledgement is a human's; " <> _] = lines(:error)
    assert CLI.run(Task, ["--ack", "4be1c09", "--as", "agent:x"], %{ctx | env: %{}}) == 2
    _ = lines(:error)

    assert CLI.run(Task, ["--ack", "4be1c09", "--as", "holsee"], %{ctx | env: %{}}) == 0
    assert [%{"ack" => %{"by" => "holsee", "at" => _at}}] = entries(ctx.root)
  end

  test "--list shows each claim's state, and --revoke removes one", %{ctx: ctx} do
    assert CLI.run(Task, ["4be1c09", "--equivalent", "--reason", "same"], ctx) == 0
    assert CLI.run(Task, ["0a91c3e", "--equivalent", "--reason", "cap"], ctx) == 0
    _ = lines(:info)

    assert CLI.run(Task, ["--list"], ctx) == 0

    assert lines(:info) == [
             "Client.backoff/1:integer:0a91c3e  applies  cap  (by agent:builder-3)",
             "Grant.check/2:relational:4be1c09  unacked  same  (by agent:builder-3)"
           ]

    File.write!(Path.join(ctx.root, "lib/demo/grant.ex"), String.replace(@grant, ">", "<"))
    assert CLI.run(Task, ["--list"], ctx) == 0
    assert "Grant.check/2:relational:4be1c09  lapsed  same  (by agent:builder-3)" in lines(:info)

    assert CLI.run(Task, ["--revoke", "4be1"], ctx) == 0
    assert lines(:info) == ["revoked the claim on Grant.check/2:relational:4be1c09"]
    assert [%{"id" => "Client.backoff/1:integer:0a91c3e"}] = entries(ctx.root)
  end

  # HOL-601: the function is as it was when claimed, but no mutant has the claim's key.
  test "--list says when no mutant has a claim's key any more", %{ctx: ctx} do
    assert CLI.run(Task, ["0a91c3e", "--equivalent", "--reason", "cap"], ctx) == 0
    {:ok, %{entries: [entry]} = triage} = Triage.read(ctx.root)
    :ok = Triage.write(ctx.root, %{triage | entries: [Map.update!(entry, "key", &(&1 <> "0"))]})
    _ = lines(:info)

    assert CLI.run(Task, ["--list"], ctx) == 0

    assert lines(:info) == [
             "Client.backoff/1:integer:0a91c3e  unmatched  cap  (by agent:builder-3)"
           ]

    # Nor does a run plan the mutants of a file the config leaves out.
    :ok = Triage.write(ctx.root, %{triage | entries: [entry]})
    File.write!(Path.join(ctx.root, ".juggernaut.exs"), ~s([exclude: ["lib/demo/client.ex"]]))
    assert CLI.run(Task, ["--list"], ctx) == 0
    assert ["Client.backoff/1:integer:0a91c3e  unmatched  " <> _] = lines(:info)

    File.write!(Path.join(ctx.root, ".juggernaut.exs"), "[paths: []]")
    assert CLI.run(Task, ["--list"], ctx) == 2
    assert ["error: .juggernaut.exs: " <> _] = lines(:error)
  end

  test "--list lists every claim when a file does not parse, that file's as lapsed", %{ctx: ctx} do
    assert CLI.run(Task, ["0a91c3e", "--equivalent", "--reason", "cap"], ctx) == 0
    assert CLI.run(Task, ["4be1c09", "--equivalent", "--reason", "same"], ctx) == 0
    _ = lines(:info)

    File.write!(Path.join(ctx.root, "lib/demo/client.ex"), "defmodule Demo do def f(, do: 1 end")
    assert CLI.run(Task, ["--list"], ctx) == 0

    assert [client, grant] = lines(:info)
    assert client =~ "Client.backoff/1:integer:0a91c3e  lapsed  cap"
    refute grant =~ "lapsed"
  end

  test "no claims lists as such", %{ctx: ctx} do
    assert CLI.run(Task, ["--list"], ctx) == 0
    assert lines(:info) == ["no triage claims"]
  end

  test "unknown ids, a missing run and a malformed file are exit 2", %{ctx: ctx, tmp_dir: dir} do
    assert CLI.run(Task, ["fffffff", "--equivalent", "--reason", "x"], ctx) == 2
    assert lines(:error) == [~s(error: unknown mutant id "fffffff")]

    assert CLI.run(Task, ["--revoke", "4be1c09"], ctx) == 2
    assert lines(:error) == [~s(error: no triage claim for "4be1c09")]

    empty = Path.join(dir, "empty")
    File.mkdir_p!(empty)
    assert CLI.run(Task, ["4be1c09", "--equivalent", "--reason", "x"], %{ctx | root: empty}) == 2
    assert ["error: there is no recorded run to triage; " <> _] = lines(:error)

    File.write!(Triage.path(ctx.root), "{")
    assert CLI.run(Task, ["--list"], ctx) == 2
    assert ["error: .juggernaut.triage.json: " <> _] = lines(:error)
  end

  test "a claim whose file is gone is exit 2", %{ctx: ctx} do
    File.rm!(Path.join(ctx.root, "lib/demo/grant.ex"))
    assert CLI.run(Task, ["4be1c09", "--equivalent", "--reason", "x"], ctx) == 2
    assert lines(:error) == ["error: cannot read lib/demo/grant.ex"]
  end

  test "actor/1 trims JUGGERNAUT_ACTOR and treats blank as none" do
    assert Task.actor(%{"JUGGERNAUT_ACTOR" => "  holsee "}) == "holsee"
    assert Task.actor(%{"JUGGERNAUT_ACTOR" => "  "}) == nil
    assert Task.actor(%{}) == nil
  end
end
