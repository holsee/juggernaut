defmodule Juggernaut.Sandbox.WatchTest do
  @moduledoc """
  The run's watch over its sandbox (HOL-166), on scratch projects only: the regressions
  of HOL-157 (a wipe), HOL-162 (a test that tidies its own files) and HOL-166 (a boot
  file rewritten in place, a rewrite then a delete, a link out of the sandbox, a wipe
  while another worker recycles).
  """
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.FakeVm
  alias Juggernaut.Peer.Boot
  alias Juggernaut.Pool.Worker
  alias Juggernaut.Sandbox
  alias Juggernaut.Sandbox.Sync
  alias Juggernaut.Sandbox.Watch

  @moduletag :tmp
  @no_git &__MODULE__.no_git/2

  def no_git(_args, _dir), do: {:error, "fatal: not a git repository"}

  setup %{tmp_dir: dir} do
    root = Path.join(dir, "project")
    sandbox = Path.join(dir, "build/sandbox")

    for {rel, content} <- [
          {"mix.exs", "defmodule P.MixProject do\nend\n"},
          {"mix.lock", "%{}\n"},
          {"config/config.exs", "import Config\n"},
          {"lib/a.ex", "defmodule A do\nend\n"},
          {"test/test_helper.exs", "ExUnit.start()\n"},
          {"test/support/case.ex", "# support\n"},
          {"test/a_test.exs", "# a test\n"},
          {"test/tmp/.gitkeep", ""},
          {".formatter.exs", "[]\n"},
          {"src/s.ex", "defmodule S do\nend\n"}
        ] do
      write(root, rel, content)
    end

    # lib/a.ex is a metamutant: the sandbox holds its rendering, not the project's file.
    overrides = %{"lib/a.ex" => "defmodule A do\n  # rendered\nend\n"}
    {:ok, _report} = Sandbox.sync(root, sandbox: sandbox, git: @no_git, overrides: overrides)
    %{root: root, sandbox: sandbox, overrides: overrides}
  end

  defp write(root, rel, content) do
    path = Path.join(root, rel)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
  end

  defp watch(ctx) do
    start_supervised!({Watch, root: ctx.root, sandbox: ctx.sandbox, overrides: ctx.overrides})

    on_exit(fn -> Watch.stop(ctx.sandbox) end)
  end

  defp sandbox_file(ctx, rel), do: File.read!(Path.join(ctx.sandbox, rel))
  defp synced(ctx, rel), do: Map.fetch!(Sync.hashes(ctx.sandbox), rel)

  test "with no watch for a sandbox, a check and a take answer nothing", ctx do
    assert Watch.check(ctx.sandbox) == 0
    assert Watch.take(ctx.sandbox) == :ok
  end

  test "a test that tidies its own files is no loss: put back quietly (.gitkeep, HOL-162)",
       ctx do
    watch(ctx)
    File.rm_rf!(Path.join(ctx.sandbox, "test/tmp"))
    File.mkdir_p!(Path.join(ctx.sandbox, "test/tmp"))
    File.rm!(Path.join(ctx.sandbox, "test/a_test.exs"))
    assert Watch.check(ctx.sandbox) == 1
    assert Watch.take(ctx.sandbox) == :ok
    assert File.exists?(Path.join(ctx.sandbox, "test/tmp/.gitkeep"))
    assert sandbox_file(ctx, "test/a_test.exs") == "# a test\n"
  end

  test "a wipe of the boot files is a loss, every file put back as the sync made it (HOL-157)",
       ctx do
    watch(ctx)
    mix_exs = sandbox_file(ctx, "mix.exs")
    for rel <- ~w(mix.exs mix.lock lib/a.ex), do: File.rm!(Path.join(ctx.sandbox, rel))
    File.rm_rf!(Path.join(ctx.sandbox, "config"))
    File.rm_rf!(Path.join(ctx.sandbox, "test/support"))

    assert Watch.take(ctx.sandbox) ==
             {:lost, ~w(config/config.exs lib/a.ex mix.exs mix.lock test/support/case.ex), []}

    assert sandbox_file(ctx, "mix.exs") == mix_exs
    # The metamutant's rendering, not the project's source.
    assert sandbox_file(ctx, "lib/a.ex") =~ "# rendered"
    assert Watch.take(ctx.sandbox) == :ok
  end

  test "a boot file rewritten in place is seen and put back (HOL-166)", ctx do
    watch(ctx)
    path = Path.join(ctx.sandbox, "mix.exs")
    inode = File.stat!(path).inode
    # As File.copy/2 did over the live mix.exs: the same file, other content.
    {:ok, file} = File.open(path, [:write, :binary])
    :ok = IO.binwrite(file, "# mix.exs\n")
    :ok = File.close(file)
    assert File.stat!(path).inode == inode

    assert Watch.take(ctx.sandbox) == {:lost, ["mix.exs"], []}
    assert Sync.hash(sandbox_file(ctx, "mix.exs")) == synced(ctx, "mix.exs")
  end

  test "a boot file rewritten then deleted comes back as synced, not as rewritten", ctx do
    watch(ctx)
    path = Path.join(ctx.sandbox, "lib/a.ex")
    File.write!(path, "defmodule A do\n  # a mutant wrote this\nend\n")
    File.rm!(path)

    assert Watch.take(ctx.sandbox) == {:lost, ["lib/a.ex"], []}
    assert sandbox_file(ctx, "lib/a.ex") == "defmodule A do\n  # rendered\nend\n"
  end

  test "a directory replaced with a link out of the sandbox is never written through", ctx do
    watch(ctx)
    outside = Path.join(Path.dirname(ctx.sandbox), "outside")
    File.mkdir_p!(outside)
    File.rm_rf!(Path.join(ctx.sandbox, "test/tmp"))
    :ok = File.ln_s(outside, Path.join(ctx.sandbox, "test/tmp"))
    File.mkdir_p!(Path.join(outside, "config"))
    File.rm_rf!(Path.join(ctx.sandbox, "config"))
    :ok = File.ln_s(Path.join(outside, "config"), Path.join(ctx.sandbox, "config"))

    # Each link is removed and its directory made again in the sandbox: config/config.exs
    # is a loss (a boot file), the .gitkeep is put back quietly, and nothing is written
    # through either link.
    assert Watch.take(ctx.sandbox) == {:lost, ["config/config.exs"], []}
    assert File.ls!(outside) == ["config"]
    assert File.ls!(Path.join(outside, "config")) == []
    assert File.lstat!(Path.join(ctx.sandbox, "config")).type == :directory
    assert sandbox_file(ctx, "config/config.exs") == "import Config\n"
    assert File.exists?(Path.join(ctx.sandbox, "test/tmp/.gitkeep"))
  end

  test "what differs when the watch starts is put back, and no one's loss", ctx do
    File.rm!(Path.join(ctx.sandbox, "test/tmp/.gitkeep"))
    File.write!(Path.join(ctx.sandbox, "mix.lock"), "changed by the probe's tests\n")
    watch(ctx)
    assert Watch.take(ctx.sandbox) == :ok
    assert sandbox_file(ctx, "mix.lock") == "%{}\n"
  end

  test "nothing is left beside the sandbox but the sync's own files", ctx do
    watch(ctx)
    File.rm!(Path.join(ctx.sandbox, "mix.exs"))
    assert {:lost, ["mix.exs"], []} = Watch.take(ctx.sandbox)
    Watch.stop(ctx.sandbox)
    assert File.ls!(Path.dirname(ctx.sandbox)) |> Enum.sort() == ["sandbox", "sandbox.json"]
    assert Watch.check(ctx.sandbox) == 0
  end

  test "a root file no boot reads is put back quietly", ctx do
    watch(ctx)
    File.rm!(Path.join(ctx.sandbox, ".formatter.exs"))
    assert Watch.take(ctx.sandbox) == :ok
    assert sandbox_file(ctx, ".formatter.exs") == "[]\n"
  end

  test "the source and test paths it is given are the boot files", ctx do
    write(ctx.root, "spec/test_helper.exs", "ExUnit.start()\n")

    {:ok, _report} =
      Sync.run(ctx.root, ctx.sandbox,
        dirs: ~w(lib test config src spec),
        files: ~w(mix.exs mix.lock .formatter.exs),
        overrides: ctx.overrides
      )

    start_supervised!(
      {Watch,
       root: ctx.root,
       sandbox: ctx.sandbox,
       overrides: ctx.overrides,
       paths: ["src"],
       test_paths: ["spec"]}
    )

    for rel <- ~w(src/s.ex spec/test_helper.exs lib/a.ex test/test_helper.exs),
        do: File.rm!(Path.join(ctx.sandbox, rel))

    # lib/ and test/ are not this project's source or test paths: put back quietly.
    assert Watch.take(ctx.sandbox) == {:lost, ["spec/test_helper.exs", "src/s.ex"], []}
    assert File.exists?(Path.join(ctx.sandbox, "lib/a.ex"))
  end

  test "two sandboxes are watched apart", ctx do
    watch(ctx)
    other = Path.join(Path.dirname(ctx.sandbox), "other")
    {:ok, _report} = Sandbox.sync(ctx.root, sandbox: other, git: @no_git)
    start_supervised!({Watch, root: ctx.root, sandbox: other}, id: :other)
    File.rm!(Path.join(other, "mix.exs"))
    assert Watch.take(ctx.sandbox) == :ok
    assert Watch.take(other) == {:lost, ["mix.exs"], []}
  end

  test "losses add up between takes, each file once, sorted", ctx do
    watch(ctx)
    File.rm!(Path.join(ctx.sandbox, "mix.exs"))
    assert Watch.check(ctx.sandbox) == 1
    File.rm!(Path.join(ctx.sandbox, "mix.exs"))
    File.rm!(Path.join(ctx.sandbox, "lib/a.ex"))
    assert Watch.check(ctx.sandbox) == 2
    # Gone from the project too: no longer put back.
    File.rm!(Path.join(ctx.root, "mix.lock"))
    File.rm!(Path.join(ctx.sandbox, "mix.lock"))
    File.rm!(Path.join(ctx.root, "config/config.exs"))
    File.rm!(Path.join(ctx.sandbox, "config/config.exs"))

    assert Watch.take(ctx.sandbox) ==
             {:lost, ~w(config/config.exs lib/a.ex mix.exs mix.lock),
              ~w(config/config.exs mix.lock)}
  end

  test "a clean check writes nothing and moves nothing on", ctx do
    watch(ctx)
    manifest = Sync.manifest(ctx.sandbox)
    %{inode: inode, mtime: mtime} = File.stat!(manifest)
    assert Watch.check(ctx.sandbox) == 0
    assert Watch.take(ctx.sandbox) == :ok
    assert %{inode: ^inode, mtime: ^mtime} = File.stat!(manifest)
  end

  test "a watch that goes away under a call or a stop answers as if none ran", ctx do
    # A process holding the watch's name that dies on any message, as a watch stopping.
    for request <- [&Watch.check/1, &Watch.stop/1] do
      pid = spawn(fn -> receive do: (_any -> exit(:gone)) end)
      :yes = :global.register_name({Watch, Path.expand(ctx.sandbox)}, pid)
      assert request.(ctx.sandbox) in [0, :ok]
      refute Process.alive?(pid)
    end
  end

  describe "a worker's boot" do
    # A fake VM whose boot needs the sandbox's mix.exs, as a real one does.
    defp booting(ctx, extra \\ fn _call -> :next end) do
      mix_exs = Path.join(ctx.sandbox, "mix.exs")

      fn call ->
        case extra.(call) do
          :next -> boot_call(call, mix_exs)
          answer -> answer
        end
      end
    end

    defp boot_call({:start, _peer_opts}, _mix_exs), do: :ok
    defp boot_call({Boot, :park, [_opts]}, _mix_exs), do: {:ok, %{parked_ms: 1}}

    defp boot_call({Boot, :resume, [_overrides]}, mix_exs) do
      if File.exists?(mix_exs),
        do: {:ok, %{env: %{}, databases: []}},
        else: {:error, %{stage: :load, message: "could not load mix.exs: enoent"}}
    end

    defp boot_call({Juggernaut.Peer.Runner, :run_job, [job]}, _mix_exs) do
      job.run.()
      %{status: :ok, counts: %{failed: 0}, drift: []}
    end

    defp worker(ctx, index, script) do
      worker =
        start_supervised!(
          {Worker, index: index, sandbox: ctx.sandbox, vm: {FakeVm, script}},
          id: index
        )

      assert {:ok, _info} = Worker.ready(worker)
      worker
    end

    test "a recycle inside a job that wiped the sandbox boots on it put back (HOL-166)",
         ctx do
      watch(ctx)
      test = self()
      wiping = worker(ctx, 1, booting(ctx))
      recycling = worker(ctx, 2, booting(ctx))

      # The wiping job holds until the other worker has recycled inside it.
      job = %{
        run: fn ->
          File.rm!(Path.join(ctx.sandbox, "mix.exs"))
          send(test, {:wiped, self()})
          receive do: (:go -> :ok)
        end
      }

      task = Task.async(fn -> Worker.run(wiping, job, 10_000) end)
      assert_receive {:wiped, vm}, 5_000
      assert Worker.recycle(recycling, "drift") == :ok
      send(vm, :go)
      assert {:ok, %{status: :ok}} = Task.await(task)

      assert Watch.take(ctx.sandbox) == {:lost, ["mix.exs"], []}
      assert %{recycles: [%{reason: "drift"}]} = Worker.stats(recycling)
      assert {:ok, _info} = Worker.ready(recycling)
    end

    test "a boot that failed as the sandbox was put back under it boots once more", ctx do
      watch(ctx)
      {:ok, resumes} = Agent.start_link(fn -> 0 end)

      # The first resume finds mix.exs gone (another job removed it) and fails; the watch
      # puts it back, and the worker boots again.
      first_fails = fn
        {Boot, :resume, _args} = call ->
          if Agent.get_and_update(resumes, &{&1, &1 + 1}) == 1 do
            File.rm!(Path.join(ctx.sandbox, "mix.exs"))
            {:error, %{stage: :load, message: "could not load mix.exs: enoent"}}
          else
            boot_call(call, Path.join(ctx.sandbox, "mix.exs"))
          end

        _other ->
          :next
      end

      worker = worker(ctx, 1, booting(ctx, first_fails))
      assert Worker.recycle(worker, "drift") == :ok
      assert {:ok, _info} = Worker.ready(worker)
      assert Agent.get(resumes, & &1) == 3
      assert Watch.take(ctx.sandbox) == {:lost, ["mix.exs"], []}
    end

    test "a boot that fails on a sandbox no one damaged fails as before", ctx do
      watch(ctx)

      broken = fn
        {Boot, :resume, _args} -> {:error, %{stage: :app, message: "the app failed to start"}}
        _other -> :next
      end

      worker =
        start_supervised!(
          {Worker, index: 1, sandbox: ctx.sandbox, vm: {FakeVm, booting(ctx, broken)}}
        )

      assert {:error, %{category: "pool"}} = Worker.ready(worker)
      assert Watch.take(ctx.sandbox) == :ok
    end
  end
end
