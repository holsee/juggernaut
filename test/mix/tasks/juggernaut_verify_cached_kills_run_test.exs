defmodule Mix.Tasks.JuggernautVerifyCachedKillsRunTest do
  @moduledoc """
  HOL-610's closure, end to end: a gate verdict never rests on an unverified cached kill.

  The cases are the STALE ones of the cache reviews of rounds 2 to 7d: a test file whose
  load code (code it runs as it compiles or loads, outside its tests) sets the limit
  `A.big?/1` compares with. The edit moves the limit, so a kill of `>` → `>=` cached
  under the old limit no longer holds, though no function a test ran changed. Each case
  runs with the load-code rules switched off (`:cache_load_rules?`, so the load digest
  is always nil): the cache then reuses every result, as it did before those rules.

  The later cases are those of the reviews of the verification itself, with the rules on:
  an unseen environment change makes a killing test sleep, so a timeout, `timeouts:
  :survived`, state a cut-off test leaves behind (for its own mutant or another's), an
  integration-lane killer behind a unit test that hangs or is killed by a signal, decide.
  The last cases (round 4) are a reused survivor's own tests under such a change: one
  writes a file that masks another mutant's killer, one fails, one fails for want of a
  service. A --no-cache gate runs them in its baseline, so the cached gate must too.

  Per case: a cold gate writes the cache; the edit is committed; a gate with the
  verification of cached kills undone (`verify?: false`: the cache's kills reused as they
  are) reads it; a gate with it reads it, which measures each cached kill again by its
  normal job, its cached killer first; the truth is a `--no-cache` gate after the
  project's own build in the sandbox is removed. The truth's history (its previous
  killers, `Juggernaut.Engine.killers/1`) is that of the gates before it, which name the
  same killers as the cache: a `--no-cache` verdict that hangs on its history alone is
  out of scope (review round 3, G2). Undone, the gate must be STALE (it differs from the
  truth); verified, its verdict, exit code and counts must equal the truth's.
  """
  # Mix.shell/1 and the application environment are global, so these tests run serially.
  use Juggernaut.IntegrationCase, async: false

  @moduletag :e2e
  @moduletag timeout: 1_800_000
  @moduletag capture_log: true

  alias Juggernaut.CLI
  alias Juggernaut.FixtureProject
  alias Juggernaut.PoolHelpers
  alias Juggernaut.Sandbox
  alias Juggernaut.Store
  alias Juggernaut.Store.Layout

  @fixture_a """
  defmodule ATest do
    use ExUnit.Case

    test "big?" do
      assert A.big?(11)
      refute A.big?(5)
    end
  end
  """

  @env_a """
  defmodule A do
    def big?(n), do: n > Application.get_env(:stale_cache, :limit, 0)
  end
  """

  @lim ~S'''
  defmodule ZTest.Lim do
    def limit do
      Application.put_env(:stale_cache, :limit, @@V)
      1
    end
  end

  '''

  # A test case module of the file with a function that sets the limit.
  @ta ~S'''
  defmodule ZTest.A do
    use ExUnit.Case
    def set(_x), do: Application.put_env(:stale_cache, :limit, @@V)

    test "a" do
      assert true
    end
  end

  '''

  defp tmod(body),
    do:
      "defmodule ZTest do\n  use ExUnit.Case\n" <>
        body <> "\n  test \"z\" do\n    assert true\n  end\nend\n"

  # `{case, the review it comes from, the test file with @@V for the limit}`.
  defp z_cases,
    do: [
      {:sib_testname, "fp8 n_sib_testname",
       @lim <> tmod(~S'  test "n #{ZTest.Lim.limit()}", do: assert(true)')},
      {:unquote_put, "fp8 n_unquote_put",
       tmod(~S'''
         test "u" do
           assert unquote(Application.put_env(:stale_cache, :limit, @@V)) == :ok
         end
       ''')},
      {:tpl_atom, "fp8 n_tpl_atom",
       ~S'''
       defmodule :"Elixir.ZTest.Case" do
         use ExUnit.CaseTemplate
         def configure, do: Application.put_env(:stale_cache, :limit, @@V)

         using do
           ZTest.Case.configure()
           quote do: :ok
         end
       end

       defmodule ZTest do
         use ZTest.Case

         test "z" do
           assert true
         end
       end
       '''},
      {:computed_module, "fp8 n_computed_module",
       tmod(~S'''
         m = String.to_atom("Elixir.Module")
         m.put_attribute(__MODULE__, :after_compile, {__MODULE__, :run})
         def run(_env, _bytecode), do: Application.put_env(:stale_cache, :limit, @@V)
       ''')},
      {:eval_hook, "fp8 rc_eval_hook",
       tmod(~S'''
         Code.eval_string("Module.put_attribute(mod, :after_compile, {mod, :run})", mod: __MODULE__)
         def run(_env, _bytecode), do: Application.put_env(:stale_cache, :limit, @@V)
       ''')},
      {:onload_testmod, "fp6 c_onload_testmod",
       tmod(~S'''
         @on_load :configure

         def configure do
           Application.put_env(:stale_cache, :limit, @@V)
           :ok
         end
       ''')},
      {:each_capture_testmod, "fp9 pf_c_each_capture_testmod",
       @ta <> tmod("  Enum.each([1], &ZTest.A.set/1)")},
      {:realias_testmod, "fp9 pf_r_realias_testmod",
       @ta <> tmod("  alias ZTest.A, as: L\n  @one L.set(1)\n  alias Ext.Other, as: L")},
      {:defdelegate_to_put, "fp9 pf_l_defdelegate_to_put",
       tmod(
         "  defdelegate cnt(x), to: (Application.put_env(:stale_cache, :limit, @@V); Enum), as: :count"
       )},
      {:use_sibling, "fp8 x_use_sibling",
       ~S'''
       defmodule ZTest.Setup do
         defmacro __using__(_opts) do
           Application.put_env(:stale_cache, :limit, @@V)
           quote do: :ok
         end
       end

       defmodule ZTest do
         use ExUnit.Case
         use ZTest.Setup

         test "z" do
           assert true
         end
       end
       '''},
      {:apply_put, "fp8 h_apply_put",
       tmod(~S'''
         apply(Module, :put_attribute, [__MODULE__, :after_compile, __MODULE__])
         def __after_compile__(_env, _bytecode), do: Application.put_env(:stale_cache, :limit, @@V)
       ''')}
    ]

  @ext_read ~S'''
  defmodule ZTest do
    use ExUnit.Case
    @external_resource "docs/limit.txt"
    Application.put_env(
      :stale_cache,
      :limit,
      "docs/limit.txt" |> File.read!() |> String.trim() |> String.to_integer()
    )

    test "z" do
      assert true
    end
  end
  '''

  # The final review's cases (fp10): a killing test that, after a change the cache does not
  # see, no longer fails on the mutant but sleeps on it. A verification on that test alone
  # has a timeout of about a second, so it "kills" by timeout where the mutant's normal
  # job, with a slow test in its selection, lets the test finish: the mutant survives.
  @lib_a5 """
  defmodule A do
    def big?(n), do: n > 5
  end
  """

  @t_main """
  defmodule ATest do
    use ExUnit.Case

    test "big?" do
      assert A.big?(6)
      refute A.big?(4)
      assert A.big?(100)
    end
  end
  """

  @t_slow """
  defmodule YTest do
    use ExUnit.Case

    test "slow" do
      Process.sleep(3000)
      assert A.big?(100)
    end
  end
  """

  # The mode comes from an environment variable that is not in `cache_env`.
  @t_xenv ~S'''
  defmodule XTest do
    use ExUnit.Case

    test "x" do
      r = A.big?(5)

      if System.get_env("JG_MODE") == "sleep",
        do: if(r, do: Process.sleep(2500)),
        else: refute(r)
    end
  end
  '''

  # Review round 2 (E1): a guard the test lifts itself at its end (not in `on_exit`):
  # cut off by a timeout, it stays up, and a second run on that worker raises.
  @t_left_pt ~S"""
  defmodule XTest do
    use ExUnit.Case

    test "x" do
      r = A.big?(5)

      if System.get_env("JG_MODE") == "sleep" do
        if r do
          if :persistent_term.get(:x_busy, false), do: raise("x is already running")
          :persistent_term.put(:x_busy, true)
          Process.sleep(2500)
          :persistent_term.put(:x_busy, false)
        end
      else
        refute r
      end
    end
  end
  """

  # Review round 2 (E2): a lock directory removed in `after`, which a kill by timeout
  # skips: the leftover outlives the worker, and the control then fails.
  @t_left_top ~S"""
  defmodule XTest do
    use ExUnit.Case

    test "x" do
      lock = "/tmp/jg_verify_x_lock" <> System.get_env("MIX_TEST_PARTITION", "")
      File.mkdir!(lock)

      try do
        r = A.big?(5)

        if System.get_env("JG_MODE") == "sleep",
          do: if(r, do: Process.sleep(2500)),
          else: refute(r)
      after
        File.rm_rf!(lock)
      end
    end
  end
  """

  # Review round 3 (G1): the killer is an integration test; the unit test before it hangs
  # (`@t_u_sleep`) or has its VM killed (`@t_u_kill`) under the mutant and the unseen
  # change. A fresh job runs the unit lane first and stops there.
  @t_u_sleep ~S"""
  defmodule UTest do
    use ExUnit.Case

    test "u" do
      r = A.big?(5)
      if System.get_env("JG_MODE") == "sleep" and r, do: Process.sleep(20_000)
      assert is_boolean(r)
    end
  end
  """

  @t_u_kill ~S"""
  defmodule UTest do
    use ExUnit.Case

    test "u" do
      r = A.big?(5)
      if System.get_env("JG_MODE") == "sleep" and r, do: :os.cmd(~c"kill -9 #{System.pid()}")
      assert is_boolean(r)
    end
  end
  """

  @t_k ~S"""
  defmodule KTest do
    use ExUnit.Case
    @moduletag :integration

    test "k" do
      refute A.big?(5)
    end
  end
  """

  @t_main_a """
  defmodule ATest do
    use ExUnit.Case

    test "big?" do
      assert A.big?(6)
      refute A.big?(4)
      assert A.big?(100)
    end
  end
  """

  # Review round 3 (f2): a cut-off run of an `A` mutant leaves a guard up on its VM; a `B`
  # mutant truly survives on a clean one. One worker, so the order of the jobs decides.
  @lib_b """
  defmodule B do
    def go?(n), do: n > 5
  end
  """

  @t_b """
  defmodule BTest do
    use ExUnit.Case

    test "go?" do
      Process.sleep(1500)
      assert B.go?(6)
      refute B.go?(4)
      assert B.go?(100)
    end
  end
  """

  @t_x_ab ~S"""
  defmodule XTest do
    use ExUnit.Case

    test "x" do
      if System.get_env("JG_MODE") == "sleep" do
        if A.big?(5) or B.go?(5) do
          if :persistent_term.get(:x_busy, false), do: raise("x is already running")
          :persistent_term.put(:x_busy, true)
          Process.sleep(if A.big?(5), do: 4000, else: 100)
          :persistent_term.put(:x_busy, false)
        end
      else
        refute A.big?(5)
        refute B.go?(5)
      end
    end
  end
  """

  # The mode comes from the load code of another test file.
  @t_x ~S'''
  defmodule XTest do
    use ExUnit.Case

    test "x" do
      r = A.big?(5)

      if Application.get_env(:stale_cache, :mode) == :assert,
        do: refute(r),
        else: if(r, do: Process.sleep(2500))
    end
  end
  '''

  @t_mode ~S'''
  defmodule ZTest do
    use ExUnit.Case
    @on_load :configure

    def configure do
      Application.put_env(:stale_cache, :mode, :@@V)
      :ok
    end

    test "z" do
      assert true
    end
  end
  '''

  # `{case, review, files at the start, the edit, options}`: `rules: true` keeps the
  # load-code rules on; `env:` is set after the first run, as the unseen change.
  # Review round 4 (verify-baseline): a reused survivor's own tests, which cover no other
  # mutant, under a change the cache does not see. A --no-cache gate runs them in its
  # baseline; a cached gate must too.
  @marker "/tmp/jg_verify_marker"

  @lib_bf """
  defmodule B do
    def f(x), do: x + 1
  end
  """

  # The only killer of A's `>=` mutant, unless the marker is there.
  @t_k_marker ~S"""
  defmodule KTest do
    use ExUnit.Case

    test "k" do
      if File.exists?("/tmp/jg_verify_marker"), do: assert(true), else: refute(A.big?(5))
    end
  end
  """

  # B's test: B's mutants survive it; under the unseen change it writes the marker.
  @t_s_marker ~S"""
  defmodule BTest do
    use ExUnit.Case

    test "s" do
      assert is_integer(B.f(1))
      if System.get_env("JG_MODE") == "sleep", do: File.write!("/tmp/jg_verify_marker", "x")
    end
  end
  """

  # B's test, failing with no mutant under the unseen change.
  @t_s_broken ~S"""
  defmodule BTest do
    use ExUnit.Case

    test "s" do
      assert is_integer(B.f(1))
      if System.get_env("JG_MODE") == "sleep", do: flunk("broken under JG_MODE")
    end
  end
  """

  @lib_d """
  defmodule D do
    def over?(n), do: n > 10
  end
  """

  @lib_c """
  defmodule C do
    def g(x), do: x + 2
  end
  """

  @t_d """
  defmodule DTest do
    use ExUnit.Case

    test "over?" do
      assert D.over?(11)
      refute D.over?(9)
      assert D.over?(50)
    end
  end
  """

  @t_l_plain """
  defmodule LTest do
    use ExUnit.Case

    test "edge" do
      refute D.over?(10)
    end
  end
  """

  # C's test fails, with no mutant, where the environment lacks a service (JG_R=1).
  @t_c_fail ~S"""
  defmodule CTest do
    use ExUnit.Case

    test "g" do
      assert is_integer(C.g(3))
      if System.get_env("JG_R") == "1", do: raise("needs a service JG_R=1 points to")
    end
  end
  """

  defp disk(b_test),
    do: %{
      ".juggernaut.exs" => ~s([core: ["lib/a.ex"], thresholds: [changed: 0]]\n),
      "lib/a.ex" => @lib_a5,
      "lib/b.ex" => @lib_bf,
      "test/a_test.exs" => @t_main,
      "test/k_test.exs" => @t_k_marker,
      "test/b_test.exs" => b_test
    }

  defp cases do
    zs =
      for {name, review, template} <- z_cases() do
        {name, review, %{"test/z_test.exs" => v(template, 5)},
         %{"test/z_test.exs" => v(template, 10)}, []}
      end

    zs ++
      [
        {:ext_docs, "fp8 n_ext_docs",
         %{"docs/limit.txt" => "5\n", "test/z_test.exs" => @ext_read},
         %{"docs/limit.txt" => "10\n"}, []},
        {:env_timeout, "fp10 b env_timeout",
         %{
           "lib/a.ex" => @lib_a5,
           "test/a_test.exs" => @t_main,
           "test/x_test.exs" => @t_xenv,
           "test/y_test.exs" => @t_slow
         }, %{}, rules: true, env: {"JG_MODE", "sleep"}},
        {:left_pt, "fp10 e left_pt", left(@t_left_pt), %{},
         rules: true, env: {"JG_MODE", "sleep"}},
        {:left_pt_survived, "fp10 e left_pt_survived",
         Map.put(
           left(@t_left_pt),
           ".juggernaut.exs",
           ~s([core: ["lib/**"], timeouts: :survived]\n)
         ), %{}, rules: true, env: {"JG_MODE", "sleep"}},
        {:left_top, "fp10 e left_top", left(@t_left_top), %{},
         rules: true, env: {"JG_MODE", "sleep"}},
        {:lane_surv, "fp10 g lane_surv",
         lane(@t_u_sleep, ~s([core: ["lib/**"], timeouts: :survived]\n)), %{},
         rules: true, env: {"JG_MODE", "sleep"}},
        {:lane_kill9, "fp10 g lane_kill9", lane(@t_u_kill, nil), %{},
         rules: true, env: {"JG_MODE", "sleep"}},
        {:fr_x, "fp10 fr xmod",
         %{
           "lib/a.ex" => @lib_a5,
           "lib/b.ex" => @lib_b,
           "test/a_test.exs" => @t_main_a,
           "test/b_test.exs" => @t_b,
           "test/x_test.exs" => @t_x_ab
         }, %{}, rules: true, env: {"JG_MODE", "sleep"}, workers: 1},
        {:timeouts_survived, "fp10 c/cr to_survived_cfg",
         %{
           ".juggernaut.exs" => ~s([core: ["lib/**"], timeouts: :survived]\n),
           "lib/a.ex" => @lib_a5,
           "test/a_test.exs" => @t_main,
           "test/x_test.exs" => @t_x,
           "test/y_test.exs" => @t_slow,
           "test/z_test.exs" => v(@t_mode, "assert")
         }, %{"test/z_test.exs" => v(@t_mode, "sleep")}, []},
        {:disk_mask, "fp10 i disk_mask", disk(@t_s_marker), %{},
         rules: true, env: {"JG_MODE", "sleep"}},
        {:broken_test, "fp10 i broken_test", disk(@t_s_broken), %{},
         rules: true, env: {"JG_MODE", "sleep"}},
        {:envfail, "fp10 ir envfail",
         %{
           ".juggernaut.exs" => ~s([core: ["lib/d.ex"], thresholds: [changed: 0]]\n),
           "lib/a.ex" => @lib_a5,
           "lib/d.ex" => @lib_d,
           "lib/c.ex" => @lib_c,
           "test/d_test.exs" => @t_d,
           "test/l_test.exs" => @t_l_plain,
           "test/c_test.exs" => @t_c_fail
         }, %{}, rules: true, env: {"JG_R", "1"}}
      ]
  end

  defp v(template, value), do: String.replace(template, "@@V", to_string(value))

  defp lane(unit_test, config) do
    files = %{
      "lib/a.ex" => @lib_a5,
      "test/a_test.exs" => @t_main_a,
      "test/u_test.exs" => unit_test,
      "test/integration/k_test.exs" => @t_k
    }

    if config, do: Map.put(files, ".juggernaut.exs", config), else: files
  end

  defp left(x_test),
    do: %{
      "lib/a.ex" => @lib_a5,
      "test/a_test.exs" => @t_main,
      "test/x_test.exs" => x_test,
      "test/y_test.exs" => @t_slow
    }

  setup_all do
    root = FixtureProject.copy!("stale_cache", "verify_kills", git: true)
    cover = PoolHelpers.cover_root!("verify_kills")
    Mix.shell(Mix.Shell.Process)
    Application.put_env(:juggernaut, :cache_load_rules?, false)

    on_exit(fn ->
      Application.delete_env(:juggernaut, :cache_load_rules?)
      File.rm_rf!(@marker)
      Mix.shell(Mix.Shell.IO)
      PoolHelpers.import_cover(cover)
    end)

    ctx = %{
      env: %{},
      root: root,
      deps_path: Mix.Project.deps_path(),
      worker_opts: PoolHelpers.cover_opts(cover),
      progress: fn _line -> :ok end
    }

    runs =
      Map.new(cases(), fn {name, _review, _files, _edit, _opts} = c -> {name, steps(ctx, c)} end)

    print_table(runs)
    %{runs: runs}
  end

  defp steps(ctx, {_name, _review, files, edit, opts}) do
    Application.put_env(:juggernaut, :cache_load_rules?, Keyword.get(opts, :rules, false))
    ctx = Map.put(ctx, :workers, Keyword.get(opts, :workers, 2))
    defaults = %{"lib/a.ex" => @env_a, "test/a_test.exs" => @fixture_a}
    commit!(ctx.root, Map.merge(defaults, files), true)
    # Cold: nothing of the last case cached, and the coverage index probed afresh.
    File.rm_rf!(Layout.cache_file(Store.root(ctx.root)))
    File.rm_rf!(Layout.coverage_index_file(Store.root(ctx.root)))
    first = run(ctx)
    commit!(ctx.root, edit)
    {var, value} = Keyword.get(opts, :env, {"JG_MODE", nil})
    if value, do: System.put_env(var, value)

    try do
      undone = run(Map.put(ctx, :verify?, false))
      verified = run(ctx)
      %{first: first, undone: undone, verified: verified, truth: truth(ctx)}
    after
      System.delete_env(var)
    end
  end

  defp print_table(runs) do
    IO.puts(
      "\ncase | review | undone | verified | truth | verified kills (verified/remeasured/failed/errors)"
    )

    for {name, review, _files, _edit, _opts} <- cases(), r = runs[name] do
      IO.puts(
        Enum.join(
          [name, review, row(r.undone), row(r.verified), row(r.truth), verify_row(r.verified)],
          " | "
        )
      )
    end
  end

  defp row(%{code: code, summary: nil}), do: "ERROR #{code}"

  defp row(%{code: code, summary: s}),
    do:
      "#{s["verdict"]} #{code} k#{s["counts"]["killed"]} s#{s["counts"]["survived"]} " <>
        "t#{s["counts"]["timeout"]}"

  defp verify_row(%{summary: s}) do
    case get_in(s || %{}, ["reused", "verify"]) do
      nil -> "-"
      v -> Enum.map_join(~w(verified remeasured failed errors), "/", &v[&1])
    end
  end

  # `files` written and committed; with `reset?`, a case starts: nothing else of the last
  # case's is kept but the fixture's own files.
  defp commit!(root, files, reset? \\ false) do
    keep = ~w(mix.exs mix.lock .gitignore test/test_helper.exs test/a_test.exs)

    if reset? do
      for file <- tracked(root),
          file not in keep,
          not Map.has_key?(files, file),
          do: File.rm!(Path.join(root, file))

      File.write!(Path.join(root, ".juggernaut.exs"), ~s([core: ["lib/**"]]\n))
    end

    for {file, text} <- files do
      path = Path.join(root, file)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, text)
    end

    FixtureProject.git!(root, ["add", "-A"])

    FixtureProject.git!(root, [
      "-c",
      "user.name=t",
      "-c",
      "user.email=t@t",
      "commit",
      "-qm",
      "case",
      "--allow-empty"
    ])
  end

  defp tracked(root),
    do: root |> FixtureProject.git!(["ls-files"]) |> String.split("\n", trim: true)

  # `--no-cache` with the project's own build in the sandbox removed: compiled afresh.
  defp truth(ctx) do
    File.rm_rf!(Path.join(Sandbox.dir(ctx.root), "_build/test/lib/stale_cache"))
    run(ctx, ["--no-cache"])
  end

  # Each run starts with no lock a cut-off run of `left_top` left behind, and no marker a
  # run of `disk_mask` wrote.
  defp run(ctx, argv \\ []) do
    for lock <- Path.wildcard("/tmp/jg_verify_x_lock*"), do: File.rm_rf!(lock)
    File.rm_rf!(@marker)
    workers = to_string(Map.get(ctx, :workers, 2))
    argv = ["--full" | argv] ++ ["--workers", workers | ~w(--format agent --seed 7)]
    code = CLI.run(Mix.Tasks.Juggernaut, argv, ctx)
    [json] = drain(:info)
    _errors = drain(:error)
    %{code: code, summary: Jason.decode!(json)["summary"]}
  end

  defp drain(kind) do
    receive do
      {:mix_shell, ^kind, [message]} -> [message | drain(kind)]
    after
      0 -> []
    end
  end

  # A run that ended with an error (exit 3) prints no summary.
  defp counts(%{summary: nil}), do: nil
  defp counts(run), do: Map.drop(run.summary["counts"], ["reused"])

  defp outcome(run), do: {run.code, run.summary && run.summary["verdict"], counts(run)}

  test "every case was STALE with the verification undone, the old wrong answer", %{runs: runs} do
    for {name, _review, _files, _edit, _opts} <- cases() do
      r = runs[name]
      # The edit made a difference, and the cache answered every mutant.
      refute counts(r.first) == counts(r.truth), "#{name}: the edit changed nothing"
      assert r.undone.summary["counts"]["reused"] == r.first.summary["counts"]["mutants"]
      refute outcome(r.undone) == outcome(r.truth), "#{name}: not STALE when undone"
    end
  end

  test "with the verification, every gate equals the --no-cache truth", %{runs: runs} do
    for {name, _review, _files, _edit, _opts} <- cases() do
      r = runs[name]
      assert outcome(r.verified) == outcome(r.truth), "#{name}: the verified gate is STALE"

      # Every cached kill was measured again (`verified` counts a kill again of any kind:
      # under `timeouts: :survived` a timeout kill again still scores as a survivor), unless
      # the baseline stopped the run first, as it stopped the truth.
      if r.verified.summary do
        verify = r.verified.summary["reused"]["verify"]
        assert verify["remeasured"] == r.first.summary["counts"]["killed"]
        assert verify["verified"] <= verify["remeasured"]
      end
    end
  end

  test "at least ten cases", do: assert(length(cases()) >= 10)
end
