defmodule Mix.Tasks.JuggernautStaleCacheRunTest do
  @moduledoc """
  The 0.6.0 cache review's repros (review C-1 to C-4), end to end on a copy of
  `test/fixtures/stale_cache` committed to a git repository of its own. In each case a
  gate run writes the cache, something the code rests on changes, and the next gate run
  reads the cache; the truth is a `--no-cache` run after the project's own build in the
  sandbox is removed. A cached run must give the truth's counts: a stale hit, or a result
  decided on stale compiled code, is a wrong PASS.

  The cases share one copy, run in order in `setup_all`, so the sandbox's dependencies
  compile once; each case starts from a commit of its own files.
  """
  # Mix.shell/1 and the environment are global, so these tests run serially.
  use Juggernaut.IntegrationCase, async: false

  @moduletag :e2e
  @moduletag timeout: 1_800_000
  @moduletag capture_log: true

  alias Juggernaut.CLI
  alias Juggernaut.FixtureProject
  alias Juggernaut.PoolHelpers
  alias Juggernaut.Sandbox

  @test_a """
  defmodule ATest do
    use ExUnit.Case

    test "big?" do
      assert A.big?(11)
      refute A.big?(5)
    end
  end
  """

  @limit_a """
  defmodule A do
    @limit "LIMIT.md" |> File.read!() |> String.trim() |> String.to_integer()
    def big?(n), do: n > @limit
  end
  """

  # HOL-610: code of A's own file (or, the last, of a file it builds a struct of) that A.big?
  # rests on but that is in no function A.big? runs. The change moves the limit, so a kill of
  # `>` → `>=` no longer holds: `{case, files, the file changed, from, to}`.
  @in_file [
    {:computed_name,
     %{
       "lib/a.ex" => """
       defmodule A do
         name = :limit
         def unquote(name)(), do: 5
         def big?(n), do: n > limit()
       end
       """
     }, "lib/a.ex", "do: 5", "do: 10"},
    {:own_macro,
     %{
       "lib/a.ex" => """
       defmodule A do
         defmacrop limit, do: 5
         def big?(n), do: n > limit()
       end
       """
     }, "lib/a.ex", "do: 5", "do: 10"},
    {:module_macro,
     %{
       "lib/a.ex" => """
       defmodule A.Macros do
         defmacro limit, do: 5
       end

       defmodule A do
         require A.Macros
         def big?(n), do: n > A.Macros.limit()
       end
       """
     }, "lib/a.ex", "do: 5", "do: 10"},
    {:module_call,
     %{
       "lib/a.ex" => """
       defmodule A.Limits do
         def limit, do: 5
       end

       defmodule A do
         @limit A.Limits.limit()
         def big?(n), do: n > @limit
       end
       """
     }, "lib/a.ex", "do: 5", "do: 10"},
    {:unquoted_call,
     %{
       "lib/a.ex" => """
       defmodule A.Limits do
         def limit, do: 5
       end

       defmodule A do
         require A.Limits, as: L
         def big?(n), do: n > unquote(L.limit())
       end
       """
     }, "lib/a.ex", "do: 5", "do: 10"},
    {:nested_struct,
     %{
       "lib/a.ex" => """
       defmodule A do
         defmodule State do
           defstruct limit: 5
         end

         def big?(n), do: n > %State{}.limit
       end
       """
     }, "lib/a.ex", "limit: 5", "limit: 10"},
    # Seen through Inspect.A, which the source does not write: its key rests on the content
    # of the file. The hashes test @derive itself (`Juggernaut.Cache.SurroundingsTest`).
    {:derived_inspect,
     %{
       "lib/a.ex" => """
       defmodule A do
         @derive {Inspect, only: [:a]}
         defstruct a: 1, b: 2
         def big?(n), do: n + 8 > String.length(inspect(%__MODULE__{}))
       end
       """
     }, "lib/a.ex", "only: [:a]", "only: [:a, :b]"},
    {:read_moduledoc,
     %{
       "lib/a.ex" => """
       defmodule A do
         @moduledoc "12345"
         def big?(n), do: n > String.length(@moduledoc)
       end
       """
     }, "lib/a.ex", "12345", "1234567890"},
    # Round 2: a function added that the code finds by name, as LiveView finds
    # `handle_params/3`.
    {:added_function,
     %{
       "lib/a.ex" => """
       defmodule A do
         def big?(n), do: n > limit()

         defp limit, do: if(function_exported?(__MODULE__, :wide, 0), do: 10, else: 5)
       end
       """
     }, "lib/a.ex", "  def big?", "  def wide, do: true\n\n  def big?"},
    # Round 2: code that ran as the workers started, here as a test file loaded.
    {:started_server,
     %{
       "lib/a.ex" => """
       defmodule A do
         use GenServer

         def start, do: GenServer.start(__MODULE__, nil, name: __MODULE__)

         @impl true
         def init(nil), do: {:ok, 5}

         @impl true
         def handle_call(:limit, _from, limit), do: {:reply, limit, limit}

         def big?(n), do: n > GenServer.call(__MODULE__, :limit)
       end
       """,
       "test/a_test.exs" => """
       defmodule ATest do
         use ExUnit.Case

         {:ok, _server} = A.start()

         test "big?" do
           assert A.big?(11)
           refute A.big?(5)
         end
       end
       """
     }, "lib/a.ex", "{:ok, 5}", "{:ok, 10}"},
    {:struct_of_a_module_with_no_plain_name,
     %{
       "lib/b.ex" => """
       defmodule B do
         defmodule __MODULE__.State do
           defstruct limit: 5
         end
       end
       """,
       "lib/a.ex" => "defmodule A do\n  def big?(n), do: n > %B.State{}.limit\nend\n"
     }, "lib/b.ex", "limit: 5", "limit: 10"}
  ]

  setup_all do
    root = FixtureProject.copy!("stale_cache", "stale_cache", git: true)
    cover = PoolHelpers.cover_root!("stale_cache")
    Mix.shell(Mix.Shell.Process)

    on_exit(fn ->
      System.delete_env("JG_LIMIT")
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

    %{
      in_file: Map.new(@in_file, &in_file(ctx, &1)),
      e3: e3(ctx),
      e4: e4(ctx),
      e7: e7(ctx),
      e14: e14(ctx),
      docs: docs(ctx),
      once: stalls(ctx, 1),
      e8b: stalls(ctx, 2),
      e17: e17(ctx),
      e21: e21(ctx)
    }
  end

  defp in_file(ctx, {name, files, changed, from, to}) do
    commit!(ctx.root, Map.put_new(files, "test/a_test.exs", @test_a), true)
    edited = String.replace(files[changed], from, to)
    {name, steps(ctx, fn -> commit!(ctx.root, %{changed => edited}) end)}
  end

  # A root document read while compiling, named as a string, with no @external_resource:
  # the cached run must compile A again, and must not reuse a result A's old limit gave.
  defp e3(ctx) do
    commit!(
      ctx.root,
      %{"LIMIT.md" => "5\n", "lib/a.ex" => @limit_a, "test/a_test.exs" => @test_a},
      true
    )

    steps(ctx, fn -> commit!(ctx.root, %{"LIMIT.md" => "10\n"}) end)
  end

  # Application.compile_env: a config change Mix validates against the compiled app.
  defp e4(ctx) do
    commit!(
      ctx.root,
      %{
        "config/config.exs" => "import Config\nconfig :stale_cache, limit: 5\n",
        "lib/a.ex" => """
        defmodule A do
          @limit Application.compile_env(:stale_cache, :limit)
          def big?(n), do: n > @limit
        end
        """,
        "test/a_test.exs" => @test_a
      },
      true
    )

    steps(ctx, fn ->
      commit!(ctx.root, %{
        "config/config.exs" => "import Config\nconfig :stale_cache, limit: 10\n"
      })
    end)
  end

  # An environment variable read while compiling, named in cache_env.
  defp e7(ctx) do
    commit!(
      ctx.root,
      %{
        ".juggernaut.exs" => ~s([core: ["lib/**"], cache_env: ["JG_LIMIT"]]\n),
        "lib/a.ex" => """
        defmodule A do
          @limit String.to_integer(System.get_env("JG_LIMIT", "5"))
          def big?(n), do: n > @limit
        end
        """,
        "test/a_test.exs" => @test_a
      },
      true
    )

    env = fn value ->
      System.put_env("JG_LIMIT", value)
      %{ctx | env: %{"JG_LIMIT" => value}}
    end

    first = run(env.("5"))
    cached = run(env.("10"))
    truth = truth(env.("10"))
    System.delete_env("JG_LIMIT")
    %{first: first, cached: cached, truth: truth}
  end

  # A protocol implementation added in a new file changes what a call dispatches to.
  defp e14(ctx) do
    commit!(
      ctx.root,
      %{
        "lib/lim.ex" => """
        defprotocol Lim do
          @fallback_to_any true
          def limit(x)
        end

        defimpl Lim, for: Any do
          def limit(_x), do: 5
        end
        """,
        "lib/a.ex" => "defmodule A do\n  def big?(n, x), do: n > Lim.limit(x)\nend\n",
        "test/a_test.exs" => """
        defmodule ATest do
          use ExUnit.Case

          test "big?" do
            assert A.big?(11, %{})
            refute A.big?(5, %{})
          end
        end
        """
      },
      true
    )

    steps(ctx, fn ->
      commit!(ctx.root, %{
        "lib/lim_map.ex" => "defimpl Lim, for: Map do\n  def limit(_x), do: 10\nend\n"
      })
    end)
  end

  # Review C-4: a test that names CHANGELOG.md only for a fixture of its own costs the
  # cache only its own results when the project's changelog changes (it used to cost every
  # result); a change to the STANDARDS.md another test reads drops that test's only.
  defp docs(ctx) do
    commit!(
      ctx.root,
      %{
        "STANDARDS.md" => "5\n",
        "CHANGELOG.md" => "# Changelog\n",
        "lib/a.ex" => "defmodule A do\n  def big?(n, limit), do: n > limit\nend\n",
        "lib/b.ex" => "defmodule B do\n  def double(n), do: n * 2\nend\n",
        "test/a_test.exs" => """
        defmodule ATest do
          use ExUnit.Case

          test "big?" do
            limit = "STANDARDS.md" |> File.read!() |> String.trim() |> String.to_integer()
            assert A.big?(11, limit)
            refute A.big?(5, limit)
          end
        end
        """,
        "test/b_test.exs" => """
        defmodule BTest do
          use ExUnit.Case

          @tag :tmp_dir
          test "double", %{tmp_dir: dir} do
            File.write!(Path.join(dir, "CHANGELOG.md"), "x")
            assert B.double(2) == 4
            assert B.double(3) == 6
          end
        end
        """
      },
      true
    )

    first = run(ctx)
    commit!(ctx.root, %{"CHANGELOG.md" => "# Changelog\n\n## [Unreleased]\n"})
    changelog = run(ctx)
    commit!(ctx.root, %{"STANDARDS.md" => "10\n"})
    standards = run(ctx)
    truth = truth(ctx)
    %{first: first, changelog: changelog, standards: standards, truth: truth}
  end

  # Only the `n + 2` mutant stalls, and only its first `times` runs. Once, it passes when
  # it runs again after its tests ran with no mutant (HOL-473). Twice, that run times out
  # too, and the kill does not repeat in the confirmation (review C-2, HOL-188).
  defp stalls(ctx, times) do
    marker = Path.join(ctx.root, "_build/stalled_#{times}")
    File.rm_rf!(marker)

    commit!(
      ctx.root,
      %{
        "lib/a.ex" => "defmodule A do\n  def f(n), do: n + 1\nend\n",
        "test/a_test.exs" => """
        defmodule ATest do
          use ExUnit.Case

          test "f" do
            v = A.f(1)

            if v == 3 and stalled() < #{times} do
              File.write!(#{inspect(marker)}, "x", [:append])
              Process.sleep(5_000)
            end

            assert v in [2, 3]
          end

          defp stalled do
            case File.read(#{inspect(marker)}) do
              {:ok, runs} -> byte_size(runs)
              {:error, :enoent} -> 0
            end
          end
        end
        """
      },
      true
    )

    first = run(ctx)
    second = run(ctx)
    %{first: first, second: second}
  end

  # Review R2-1: a file under the test paths that lib code reads while it compiles is a
  # global input of the cache key; the build key must hold it too, or the run decides its
  # results on code compiled from the old file and caches them.
  defp e17(ctx) do
    commit!(
      ctx.root,
      %{
        "test/fixtures/limit.txt" => "5\n",
        "lib/a.ex" => """
        defmodule A do
          @limit "test/fixtures/limit.txt" |> File.read!() |> String.trim() |> String.to_integer()
          def big?(n), do: n > @limit
        end
        """,
        "test/a_test.exs" => @test_a
      },
      true
    )

    steps(ctx, fn -> commit!(ctx.root, %{"test/fixtures/limit.txt" => "10\n"}) end)
  end

  # Review R2-2: a document the application reads at boot, named in a compiled source no
  # job's footprint holds: an input of every result. Last, as it starts an application.
  defp e21(ctx) do
    mix = File.read!(Path.join(ctx.root, "mix.exs"))

    commit!(
      ctx.root,
      %{
        "STANDARDS.md" => "5\n",
        "mix.exs" =>
          String.replace(
            mix,
            "def application, do: [extra_applications: [:logger]]",
            "def application, do: [mod: {StaleCache.App, []}, extra_applications: [:logger]]"
          ),
        "lib/app.ex" => """
        defmodule StaleCache.App do
          use Application

          def start(_type, _args) do
            limit = "STANDARDS.md" |> File.read!() |> String.trim() |> String.to_integer()
            :persistent_term.put(:stale_cache_limit, limit)
            Supervisor.start_link([], strategy: :one_for_one)
          end
        end
        """,
        "lib/a.ex" => """
        defmodule A do
          def big?(n), do: n > :persistent_term.get(:stale_cache_limit)
        end
        """,
        "test/a_test.exs" => @test_a
      },
      true
    )

    steps(ctx, fn -> commit!(ctx.root, %{"STANDARDS.md" => "10\n"}) end)
  end

  defp steps(ctx, change) do
    first = run(ctx)
    change.()
    cached = run(ctx)
    %{first: first, cached: cached, truth: truth(ctx)}
  end

  # `files` written and committed; with `reset?`, a case starts: nothing else of the last
  # case's is kept but the fixture's own files.
  defp commit!(root, files, reset? \\ false) do
    keep = ~w(mix.exs mix.lock .gitignore test/test_helper.exs)

    if reset? do
      for file <- tracked(root),
          file not in keep,
          not Map.has_key?(files, file),
          do: File.rm!(Path.join(root, file))

      unless Map.has_key?(files, ".juggernaut.exs"),
        do: File.write!(Path.join(root, ".juggernaut.exs"), ~s([core: ["lib/**"]]\n))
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
      "case"
    ])
  end

  defp tracked(root),
    do: root |> FixtureProject.git!(["ls-files"]) |> String.split("\n", trim: true)

  # `--no-cache` with the project's own build in the sandbox removed: compiled afresh.
  defp truth(ctx) do
    File.rm_rf!(Path.join(Sandbox.dir(ctx.root), "_build/test/lib/stale_cache"))
    run(ctx, ["--no-cache"])
  end

  defp run(ctx, argv \\ []) do
    argv = ["--full" | argv] ++ ~w(--workers 2 --format agent --seed 7)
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

  defp counts(run), do: Map.drop(run.summary["counts"], ["reused"])

  # The change made a difference, and the cached run saw it as a fresh one does.
  defp assert_truth(%{first: first, cached: cached, truth: truth}) do
    refute counts(first) == counts(truth)
    assert counts(cached) == counts(truth)
    assert {cached.code, cached.summary["verdict"]} == {truth.code, truth.summary["verdict"]}
  end

  for {name, _files, _changed, _from, _to} <- @in_file do
    test "HOL-610: an edit to code outside the functions that ran is measured: #{name}",
         %{in_file: runs} do
      assert_truth(runs[unquote(name)])
    end
  end

  test "C-1: a root document read while compiling recompiles the sandbox", %{e3: e3} do
    assert_truth(e3)
  end

  test "C-6: a compile_env value changed in config/ recompiles the sandbox", %{e4: e4} do
    assert_truth(e4)
    refute e4.cached.code == 3
  end

  test "C-1: a cache_env variable read while compiling recompiles the sandbox", %{e7: e7} do
    assert_truth(e7)
    assert e7.cached.summary["reused"]["miss"]["globals"] =~ "environment variables changed"
  end

  test "C-3: a protocol implementation added in a new file drops the results", %{e14: e14} do
    assert_truth(e14)
    assert answered(e14.cached) == 0
  end

  # What the cache answered: the results a gate reused, and the kills it measured again
  # (HOL-610: a gate reuses no kill).
  defp answered(run) do
    reused = run.summary["reused"]
    run.summary["counts"]["reused"] + ((reused["verify"] || %{})["remeasured"] || 0)
  end

  test "C-4: a named document drops only the results of the tests that name it", %{docs: docs} do
    total = docs.first.summary["counts"]["mutants"]

    # The changelog drops B's results, whose test names it; the standards A's, whose test
    # reads it. Neither drops the other's.
    by_changelog = answered(docs.changelog)
    by_standards = answered(docs.standards)
    assert by_changelog > 0 and by_standards > 0
    assert by_changelog + by_standards == total

    assert counts(docs.standards) == counts(docs.truth)
    refute counts(docs.first) == counts(docs.truth)
  end

  test "C-2: a timeout kill that does not repeat is unproven, and the run incomplete",
       %{e8b: e8b} do
    first = e8b.first.summary
    assert first["counts"]["unproven"] == 1
    assert e8b.first.code == 1 and first["verdict"] == "incomplete"

    # Not cached: the next run decides it afresh.
    assert answered(e8b.second) == first["counts"]["mutants"] - 1
    refute e8b.second.summary["verdict"] == "pass"
  end

  test "HOL-473: a mutant that times out once and then passes survives, and the gate fails",
       %{once: once} do
    first = once.first.summary
    assert first["counts"]["survived"] == 1 and first["counts"]["unproven"] == 0
    assert once.first.code == 1 and first["verdict"] == "fail"
    assert counts(once.second) == counts(once.first)
    assert once.second.code == 1 and once.second.summary["verdict"] == "fail"
  end

  test "R2-1: a test-path file read while compiling recompiles the sandbox", %{e17: e17} do
    assert_truth(e17)
  end

  test "R2-2: a document read at application boot drops every result", %{e21: e21} do
    assert_truth(e21)
    assert answered(e21.cached) == 0
  end
end
