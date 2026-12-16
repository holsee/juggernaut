defmodule Mix.Tasks.JuggernautBootRecordRunTest do
  @moduledoc """
  HOL-610, round 3: the code that runs as the workers start, end to end on a copy of
  `test/fixtures/stale_cache` committed to a git repository of its own (the review of
  57978ba, `refute-boot` and `refute-tests-docs-cost`). In each case a gate run writes the
  cache, something changes, and the next gate run reads the cache; the truth is a
  `--no-cache` run after the project's own build in the sandbox is removed. A cached run
  must give the truth's counts, and an edit that changes nothing that ran must keep the
  cached results.

  The cases share one copy, run in order in `setup_all`, so the sandbox's dependencies
  compile once; each case starts from a commit of its own files.
  """
  # Mix.shell/1 and the environment are global, so these tests run serially.
  use Juggernaut.IntegrationCase, async: false

  @moduletag :e2e
  @moduletag timeout: 1_800_000
  @moduletag capture_log: true

  alias Juggernaut.CLI
  alias Juggernaut.Engine
  alias Juggernaut.FixtureProject
  alias Juggernaut.Pool
  alias Juggernaut.PoolHelpers
  alias Juggernaut.Sandbox
  alias Juggernaut.Store
  alias Juggernaut.Store.Layout

  @test_a """
  defmodule ATest do
    use ExUnit.Case

    test "big?" do
      assert A.big?(11)
      refute A.big?(5)
    end
  end
  """

  @test_b """
  defmodule BTest do
    use ExUnit.Case

    test "double" do
      assert B.double(2) == 4
      assert B.double(3) == 6
    end
  end
  """

  # A reads a term that code run at the start puts.
  @term_a "defmodule A do\n  def big?(n), do: n > :persistent_term.get({A, :limit})\nend\n"
  @limits "defmodule A.Limits do\n  def initial, do: 5\nend\n"

  @server """
  defmodule A.Server do
    use GenServer

    def start_link(_arg), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

    @impl true
    def init(nil) do
      :persistent_term.put({A, :limit}, A.Limits.initial())
      {:ok, nil}
    end
  end
  """

  @app """
  defmodule A.App do
    use Application

    def start(_type, _args), do: Supervisor.start_link([A.Server], strategy: :one_for_one)
  end
  """

  # init/1 reads a data file under priv/ at run time, as code that loads a table does.
  @server_priv """
  defmodule A.Server do
    use GenServer

    def start_link(_arg), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

    @impl true
    def init(nil) do
      limit =
        :stale_cache
        |> :code.priv_dir()
        |> Path.join("limit.txt")
        |> File.read!()
        |> String.trim()
        |> String.to_integer()

      :persistent_term.put({A, :limit}, limit)
      {:ok, nil}
    end
  end
  """

  # A reads a limit from the application environment.
  @alias_as_use "alias ZTest.Setup, as: S\n  use S"
  @prefix_use "use Elixir.ZTest.Setup"
  @env_a "defmodule A do\n  def big?(n), do: n > Application.fetch_env!(:stale_cache, :limit)\nend\n"

  # HOL-610, round 7d: load code reads the limit from a document named only as a string.
  @names_root """
  defmodule ZTest do
    use ExUnit.Case
    @root Path.expand("..", __DIR__)

    test "z" do
      assert File.dir?(@root)
    end
  end
  """

  @reads_document """
  defmodule ZTest do
    use ExUnit.Case

    Application.put_env(
      :stale_cache,
      :limit,
      "docs/limit.txt" |> File.read!() |> String.trim() |> String.to_integer()
    )

    test "z" do
      assert true
    end
  end
  """

  # A module whose doc holds an example, which `doctest D` in `test/d_test.exs` runs; with
  # the A that `test/a_test.exs` tests.
  @doc_d ~S'''
  defmodule D do
    @doc """
    Doubles.

        iex> D.double(3)
        6
    """
    def double(n), do: n * 2
  end
  '''

  # The same module with a second, weaker example.
  @doc_d2 String.replace(@doc_d, "      6\n", "      6\n\n      iex> D.double(0)\n      0\n")

  @plain_a "defmodule A do\n  def big?(n), do: n > 5\nend\n"
  # A after an extract-module refactor: the comparison's left side goes through N.
  @n_a "defmodule A do\n  def big?(n), do: N.id(n) > 5\nend\n"
  @n1 "defmodule N do\n  def id(v), do: v\nend\n"
  # N edited: 5 now reads as 4, so `n >= 5` and `n > 4` survive.
  @n2 "defmodule N do\n  def id(v), do: if(v == 5, do: 4, else: v)\nend\n"
  @scope_n ~s([core: ["lib/**"], exclude: ["lib/n.ex"]]\n)
  # N reads a persisted attribute of its own at run time: 0 there reads as 4.
  @n_attr0 "defmodule N do\n  Module.register_attribute(__MODULE__, :tweak, persist: true)\n  @tweak 0\n\n  def id(v), do: if(v == hd(__MODULE__.__info__(:attributes)[:tweak]), do: 4, else: v)\nend\n"
  # Kills every mutant of `n > 5`.
  @gate_test "defmodule ATest do\n  use ExUnit.Case\n\n  test \"big?\" do\n    assert A.big?(11)\n    assert A.big?(6)\n    refute A.big?(5)\n    refute A.big?(4)\n  end\nend\n"

  # A test of A whose low point comes from `low`, with `head` in the module body: a low
  # point of 0 kills fewer of A's mutants than 5 does.
  defp low_test(head, low) do
    """
    defmodule ATest do
      use ExUnit.Case
      #{head}

      test "big?" do
        assert A.big?(11)
        refute A.big?(#{low})
      end
    end
    """
  end

  # A test file whose own module sets the limit `A` reads in an `@on_load` function.
  defp on_load_test(limit) do
    """
    defmodule ZTest do
      use ExUnit.Case
      @on_load :limit

      def limit do
        Application.put_env(:stale_cache, :limit, #{limit})
        :ok
      end

      test "z" do
        assert true
      end
    end
    """
  end

  # A test file whose test module uses another module of the file, which sets the limit,
  # however it names it.
  # HOL-610, round 7d: a test name calls a sibling module that sets the limit.
  defp test_name_test(limit) do
    """
    defmodule ZTest.Lim do
      def limit do
        Application.put_env(:stale_cache, :limit, #{limit})
        "limit"
      end
    end

    defmodule ZTest do
      use ExUnit.Case

      test "z \#{ZTest.Lim.limit()}" do
        assert true
      end
    end
    """
  end

  # Load code that sets the limit `A` reads, in a form rule D trusts (round 7e, rule H).
  defp put_test(limit, form) do
    put = "Application.put_env(:stale_cache, :limit, #{limit})"

    body =
      case form do
        :name ->
          "  test \"z \#{#{put}}\" do\n    assert true\n  end\n"

        :unquote ->
          "  test \"z\" do\n    assert unquote(#{put}) == :ok\n  end\n"

        :setup ->
          "  setup do\n    _ = unquote(#{put})\n    :ok\n  end\n\n" <>
            "  test \"z\" do\n    assert true\n  end\n"
      end

    "defmodule ZTest do\n  use ExUnit.Case\n\n" <> body <> "end\n"
  end

  defp alias_as_twice_test(limit) do
    """
    defmodule ZTest do
      use ExUnit.Case
      alias Enum, as: E, as: F

      Application.put_env(:stale_cache, :limit, E.max([#{limit}]))

      test "z" do
        assert E.count([1]) == 1
      end
    end
    """
  end

  defp sibling_use_test(limit, directive \\ "use ZTest.Setup") do
    """
    defmodule ZTest.Setup do
      defmacro __using__(_opts) do
        Application.put_env(:stale_cache, :limit, #{limit})
        quote do: :ok
      end
    end

    defmodule ZTest do
      use ExUnit.Case
      #{directive}

      test "z" do
        assert true
      end
    end
    """
  end

  defp doctested(d, doctest) do
    %{
      "lib/a.ex" => "defmodule A do\n  def big?(n), do: n > 5\nend\n",
      "lib/d.ex" => d,
      "test/d_test.exs" => "defmodule DTest do\n  use ExUnit.Case\n  #{doctest}\nend\n"
    }
  end

  # HOL-610, round 6: a Markdown file a test file doctests (`doctest_file`), at `path`, named
  # in the test file as `named`. The examples run D.double/1, which has no docs.
  defp doctested_file(path, named) do
    %{
      "lib/a.ex" => "defmodule A do\n  def big?(n), do: n > 5\nend\n",
      "lib/d.ex" => "defmodule D do\n  def double(n), do: n * 2\nend\n",
      path => "# D\n\n```elixir\niex> D.double(3)\n6\n```\n",
      "test/d_test.exs" => "defmodule DTest do\n  use ExUnit.Case\n  #{named}\nend\n"
    }
  end

  defp weaker_example(files, path),
    do: %{path => String.replace(files[path], "D.double(3)\n6", "D.double(0)\n0")}

  @started_only ~s([core: ["lib/**"], exclude: ["lib/app.ex", "lib/server.ex"]]\n)

  # `{case, mix.exs options, files, the change}`: the change gives the files to commit.
  defp cases do
    limits10 = fn _files -> %{"lib/limits.ex" => String.replace(@limits, "5", "10")} end

    [
      # The application's supervisor starts a GenServer whose init/1 reads A.Limits.
      {:app_started, [mod: true],
       %{
         "lib/app.ex" => @app,
         "lib/server.ex" => @server,
         "lib/limits.ex" => @limits,
         "lib/a.ex" => @term_a,
         ".juggernaut.exs" => @started_only
       }, limits10},
      # A value compiled into the code that ran at the start.
      {:compile_time, [mod: true],
       %{
         "lib/app.ex" => """
         defmodule A.App do
           use Application

           @limit A.Limits.initial()

           def start(_type, _args) do
             :persistent_term.put({A, :limit}, @limit)
             Supervisor.start_link([], strategy: :one_for_one)
           end
         end
         """,
         "lib/limits.ex" => @limits,
         "lib/a.ex" => @term_a,
         ".juggernaut.exs" => ~s([core: ["lib/**"], exclude: ["lib/app.ex"]]\n)
       }, limits10},
      # An init/1 that a `use` of another file of the project injects.
      {:use_injects_init, [mod: true],
       %{
         "lib/app.ex" => """
         defmodule A.App do
           use Application

           def start(_type, _args), do: Supervisor.start_link([A.Limits], strategy: :one_for_one)
         end
         """,
         "lib/table.ex" => """
         defmodule A.Table do
           defmacro __using__(_opts) do
             quote do
               use GenServer

               def start_link(_arg), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

               @impl true
               def init(nil) do
                 :persistent_term.put({A, :limit}, 5)
                 {:ok, nil}
               end
             end
           end
         end
         """,
         "lib/limits.ex" => "defmodule A.Limits do\n  use A.Table\nend\n",
         "lib/a.ex" => @term_a,
         ".juggernaut.exs" =>
           ~s([core: ["lib/**"], exclude: ["lib/app.ex", "lib/table.ex", "lib/limits.ex"]]\n)
       }, &edited(&1, "lib/table.ex", "{A, :limit}, 5)", "{A, :limit}, 10)")},
      # A function `@on_load` runs, as its module loads.
      {:on_load, [],
       %{
         "lib/table.ex" => """
         defmodule A.Table do
           @on_load :load

           def load do
             :persistent_term.put({A, :limit}, 5)
             :ok
           end
         end
         """,
         "lib/a.ex" => @term_a,
         ".juggernaut.exs" => ~s([core: ["lib/**"], exclude: ["lib/table.ex"]]\n)
       }, &edited(&1, "lib/table.ex", "{A, :limit}, 5)", "{A, :limit}, 10)")},
      # HOL-610, round 4: what an `@on_load` function calls in another file.
      {:on_load_callee, [],
       %{
         "lib/table.ex" => """
         defmodule A.Table do
           @on_load :load

           def load do
             :persistent_term.put({A, :limit}, A.Limits.initial())
             :ok
           end
         end
         """,
         "lib/limits.ex" => @limits,
         "lib/a.ex" => @term_a,
         ".juggernaut.exs" => ~s([core: ["lib/**"], exclude: ["lib/table.ex", "lib/limits.ex"]]\n)
       }, &edited(&1, "lib/limits.ex", "5", "10")},
      # HOL-610, round 5: an `@on_load` function calls into another `@on_load` module,
      # which calls Limits.
      {:onload_chain, [],
       %{
         "lib/a_table.ex" => """
         defmodule A.ATable do
           @on_load :load

           def load do
             :persistent_term.put({A, :limit}, A.ZTable.get())
             :ok
           end
         end
         """,
         "lib/z_table.ex" => """
         defmodule A.ZTable do
           @on_load :load

           def load do
             :persistent_term.put({A.ZTable, :v}, A.Limits.initial())
             :ok
           end

           def get, do: :persistent_term.get({A.ZTable, :v})
         end
         """,
         "lib/limits.ex" => @limits,
         "lib/a.ex" => @term_a,
         ".juggernaut.exs" =>
           ~s([core: ["lib/**"], exclude: ["lib/a_table.ex", "lib/z_table.ex", "lib/limits.ex"]]\n)
       }, &edited(&1, "lib/limits.ex", "5", "10")},
      # A setup step of the test alias that runs code of the project.
      {:setup_task, [aliases: ~s(["a.seed", "test"])],
       %{
         "lib/mix/tasks/a.seed.ex" => """
         defmodule Mix.Tasks.A.Seed do
           use Mix.Task

           @impl true
           def run(_args), do: :persistent_term.put({A, :limit}, A.Limits.initial())
         end
         """,
         "lib/limits.ex" => @limits,
         "lib/a.ex" => @term_a,
         ".juggernaut.exs" => ~s([core: ["lib/**"], exclude: ["lib/mix/**"]]\n)
       }, limits10},
      # A setup step that starts the application, before the start stage does.
      {:setup_starts_app, [mod: true, aliases: ~s(["run priv/noop.exs", "test"])],
       %{
         "priv/noop.exs" => ":ok\n",
         "lib/app.ex" => @app,
         "lib/server.ex" => @server,
         "lib/limits.ex" => @limits,
         "lib/a.ex" => @term_a,
         ".juggernaut.exs" => @started_only
       }, limits10},
      # A test file added later whose module body changes what every job sees.
      {:test_file_body, [],
       %{
         "lib/a.ex" =>
           "defmodule A do\n  def big?(n), do: n > Application.get_env(:stale_cache, :limit, 5)\nend\n",
         "lib/setup.ex" =>
           "defmodule A.Setup do\n  def wide!, do: Application.put_env(:stale_cache, :limit, 10)\nend\n",
         ".juggernaut.exs" => ~s([core: ["lib/**"], exclude: ["lib/setup.ex"]]\n)
       },
       fn _files ->
         %{
           "test/z_test.exs" => """
           defmodule ZTest do
             use ExUnit.Case

             A.Setup.wide!()

             test "wide" do
               assert A.big?(11)
             end
           end
           """
         }
       end},
      # HOL-610, round 7b: a test module's own `@on_load` function sets the limit as the
      # test file loads; its body is edited.
      {:test_module_on_load, [], %{"lib/a.ex" => @env_a, "test/z_test.exs" => on_load_test(5)},
       fn _files -> %{"test/z_test.exs" => on_load_test(10)} end},
      # Another module of the test file sets it in its `__using__`, which runs as the test
      # module that uses it compiles.
      {:test_sibling_use, [], %{"lib/a.ex" => @env_a, "test/z_test.exs" => sibling_use_test(5)},
       fn _files -> %{"test/z_test.exs" => sibling_use_test(10)} end},
      # HOL-610, round 7c: the same, named through `alias ..., as:` and with `Elixir.`.
      {:test_alias_as_use, [],
       %{"lib/a.ex" => @env_a, "test/z_test.exs" => sibling_use_test(5, @alias_as_use)},
       fn _files -> %{"test/z_test.exs" => sibling_use_test(10, @alias_as_use)} end},
      {:test_elixir_prefix_use, [],
       %{"lib/a.ex" => @env_a, "test/z_test.exs" => sibling_use_test(5, @prefix_use)},
       fn _files -> %{"test/z_test.exs" => sibling_use_test(10, @prefix_use)} end},
      # HOL-610, round 7d: a sibling module that sets it is called in a test name, which
      # runs as the file loads (rule D).
      {:test_name_sibling, [], %{"lib/a.ex" => @env_a, "test/z_test.exs" => test_name_test(5)},
       fn _files -> %{"test/z_test.exs" => test_name_test(10)} end},
      # Load code reads it from a document it names only as a string (rule E).
      {:load_reads_document, [],
       %{"lib/a.ex" => @env_a, "test/z_test.exs" => @reads_document, "docs/limit.txt" => "5\n"},
       fn _files -> %{"docs/limit.txt" => "10\n"} end},
      # HOL-610, round 7e, rule H: load code that sets it in a test name, an unquote
      # fragment or a setup's unquote fragment, each a form rule D trusts as it calls only
      # outside the file; its text is in the digest.
      {:test_name_put, [], %{"lib/a.ex" => @env_a, "test/z_test.exs" => put_test(5, :name)},
       fn _files -> %{"test/z_test.exs" => put_test(10, :name)} end},
      {:unquote_put, [], %{"lib/a.ex" => @env_a, "test/z_test.exs" => put_test(5, :unquote)},
       fn _files -> %{"test/z_test.exs" => put_test(10, :unquote)} end},
      {:setup_unquote_put, [], %{"lib/a.ex" => @env_a, "test/z_test.exs" => put_test(5, :setup)},
       fn _files -> %{"test/z_test.exs" => put_test(10, :setup)} end},
      # Round 7e follow-up: an alias given `as:` twice, which Elixir compiles, is no crash.
      {:alias_as_twice, [], %{"lib/a.ex" => @env_a, "test/z_test.exs" => alias_as_twice_test(5)},
       fn _files -> %{"test/z_test.exs" => alias_as_twice_test(10)} end},
      # HOL-610, round 4: a doctest is built from the docs of the module it names.
      # The edited example, `double(0)`, kills fewer of its mutants than `double(3)` does.
      {:doctest_example_changed, [], doctested(@doc_d, "doctest D"),
       &edited(&1, "lib/d.ex", "D.double(3)\n      6", "D.double(0)\n      0")},
      # Removed, with a weaker example kept, so D is still tested.
      {:doctest_example_removed, [], doctested(@doc_d2, "doctest D"),
       &edited(&1, "lib/d.ex", "      iex> D.double(3)\n      6\n\n", "")},
      {:doctest_moduledoc, [],
       doctested(
         String.replace(@doc_d, "  @doc \"\"\"\n  Doubles.", "  @moduledoc \"\"\"\n  Doubles."),
         "doctest D"
       ), &edited(&1, "lib/d.ex", "D.double(3)\n      6", "D.double(0)\n      0")},
      {:doctest_other_module, [],
       Map.put(
         doctested(String.replace(@doc_d, "D.double(3)", "C.double(3)"), "doctest D"),
         "lib/c.ex",
         "defmodule C do\n  def double(n), do: n * 2\nend\n"
       )
       |> Map.put(".juggernaut.exs", ~s([core: ["lib/**"], exclude: ["lib/d.ex"]]\n)),
       &edited(&1, "lib/d.ex", "C.double(3)\n      6", "C.double(0)\n      0")},
      {:doctest_import, [],
       doctested(String.replace(@doc_d, "D.double(3)", "double(3)"), "doctest D, import: true"),
       &edited(&1, "lib/d.ex", "double(3)\n      6", "double(0)\n      0")},
      # A document a test file doctests: named as a string, on a path built as it loads (a
      # wildcard, an attribute), which only the doctest's tag names.
      {:doctest_file_named, [], doctested_file("README.md", "doctest_file \"README.md\""),
       &weaker_example(&1, "README.md")},
      {:doctest_file_wild, [],
       doctested_file(
         "docs/d.md",
         "for f <- Path.wildcard(\"docs/*.md\"), do: doctest_file(f)"
       ), &weaker_example(&1, "docs/d.md")},
      {:doctest_file_attr, [],
       doctested_file("docs/d.md", "@docs Path.join(\"docs\", \"d.md\")\n  doctest_file @docs"),
       &weaker_example(&1, "docs/d.md")},
      # HOL-610, round 7b: a document added where a wildcard picks it up, with examples
      # that kill mutants of D.big?/1 the first document left alive.
      {:doctest_file_new_doc, [],
       %{
         "lib/a.ex" => @plain_a,
         "lib/d.ex" =>
           "defmodule D do\n  def double(n), do: n * 2\n  def big?(n), do: n > 5\nend\n",
         "docs/d.md" => "# D\n\n```elixir\niex> D.double(2)\n4\niex> D.big?(10)\ntrue\n```\n",
         "test/d_test.exs" =>
           "defmodule DTest do\n  use ExUnit.Case\n  for f <- Path.wildcard(\"docs/*.md\"), do: doctest_file(f)\n  test \"t\", do: assert(true)\nend\n"
       },
       fn _files ->
         %{"docs/e.md" => "# E\n\n```elixir\niex> D.big?(5)\nfalse\niex> D.big?(6)\ntrue\n```\n"}
       end}
    ]
  end

  # Edits that change nothing that ran: `{case, files, the change, dropped}`, where `dropped`
  # counts the scored results that rest on the outline of the edited file: those, and only
  # those, are measured again.
  defp kept do
    two = %{
      "lib/a.ex" => "defmodule A do\n  def big?(n), do: n > 5\nend\n",
      "lib/b.ex" => "defmodule B do\n  def double(n), do: n * 2\nend\n",
      "test/b_test.exs" => @test_b
    }

    [
      # A doc-only edit to a doctested module drops the results of the file that doctests it
      # (D's own mutants are not in the core here), and keeps those of a test of E, which
      # calls D.
      {:doc_edit_of_a_doctested_module,
       two
       |> Map.merge(doctested(@doc_d, "doctest D"))
       |> Map.merge(%{
         "lib/e.ex" => "defmodule E do\n  def quad(n), do: D.double(D.double(n))\nend\n",
         "test/e_test.exs" =>
           "defmodule ETest do\n  use ExUnit.Case\n\n  test \"quad\" do\n    assert E.quad(1) == 4\n    assert E.quad(2) == 8\n  end\nend\n",
         ".juggernaut.exs" => ~s([core: ["lib/**"], exclude: ["lib/d.ex"]]\n)
       }), &edited(&1, "lib/d.ex", "Doubles.", "Doubles a number."), 0},
      # HOL-610, round 7e, rule E: load code names the root and the directory above it
      # (`".."`); a file added there, not tracked, is read by no test.
      {:root_untracked, Map.put(two, "test/z_test.exs", @names_root),
       fn _files -> {:untracked, %{"erl_crash.dump" => "=erl_crash_dump:0.5\n"}} end, 0},
      {:parent_untracked, Map.put(two, "test/z_test.exs", @names_root),
       fn _files ->
         {:untracked, %{"../jg_sibling_#{System.unique_integer([:positive])}.txt" => "1\n"}}
       end, 0},
      {:function_added_elsewhere, two,
       &edited(&1, "lib/b.ex", "  def double", "  def triple(n), do: n * 3\n\n  def double"), 6},
      {:attribute_added_elsewhere, two,
       &edited(&1, "lib/b.ex", "  def double", "  @note 1\n  def double"), 6},
      {:clause_added_to_a_server,
       Map.merge(two, %{
         "lib/app.ex" => @app,
         "lib/server.ex" =>
           String.replace(
             @server,
             "  end\nend\n",
             "  end\n\n  @impl true\n  def handle_call(:get, _from, state), do: {:reply, state, state}\nend\n"
           ),
         "lib/limits.ex" => @limits,
         "lib/a.ex" => "defmodule A do\n  def big?(n), do: n > 5\nend\n",
         ".juggernaut.exs" =>
           ~s([core: ["lib/**"], exclude: ["lib/app.ex", "lib/server.ex", "lib/limits.ex"]]\n)
       }),
       &edited(
         &1,
         "lib/server.ex",
         "  def handle_call(:get",
         "  def handle_call(:put, _from, state), do: {:reply, :ok, state}\n\n  def handle_call(:get"
       ), 0},
      # HOL-610, round 5: the doctests of D rest on D's file and what D compiles in, not on
      # a module D calls when it runs, which no job ran.
      {:doctest_reach,
       two
       |> Map.merge(
         doctested(
           String.replace(
             @doc_d,
             "  def double(n)",
             "  def other, do: E.unused()\n\n  def double(n)"
           ),
           "doctest D"
         )
       )
       |> Map.merge(%{
         "lib/e.ex" => "defmodule E do\n  def unused, do: :e\nend\n",
         ".juggernaut.exs" => ~s([core: ["lib/d.ex", "lib/a.ex"]]\n)
       }), &edited(&1, "lib/e.ex", "do: :e", "do: :f"), 0}
    ]
  end

  setup_all do
    root = FixtureProject.copy!("stale_cache", "boot_record", git: true)
    cover = PoolHelpers.cover_root!("boot_record")
    Mix.shell(Mix.Shell.Process)
    mix = File.read!(Path.join(root, "mix.exs"))

    on_exit(fn ->
      Mix.shell(Mix.Shell.IO)
      PoolHelpers.import_cover(cover)
    end)

    ctx = %{
      env: %{},
      root: root,
      deps_path: Mix.Project.deps_path(),
      worker_opts: PoolHelpers.cover_opts(cover),
      progress: fn _line -> :ok end,
      mix: mix
    }

    %{
      cases: Map.new(cases(), &one_case(ctx, &1)),
      kept: Map.new(kept(), &kept_case(ctx, &1)),
      mimic: mimic(ctx),
      new_module: new_module(ctx),
      struct_field: struct_field(ctx),
      doctest_new_function: doctest_new_function(ctx),
      onload: onload_runs(ctx),
      new_struct_module: new_struct_module(ctx),
      warm: Map.new(warm_cases(), &warm_case(ctx, &1))
    }
  end

  defp edited(files, file, from, to), do: %{file => String.replace(files[file], from, to)}

  defp one_case(ctx, {name, opts, files, change}) do
    files = start_files(ctx, files, opts)
    commit!(ctx.root, files, true)
    no_coverage_index(ctx)
    first = run(ctx)
    commit!(ctx.root, change.(files))
    cached = run(ctx)
    {name, %{first: first, cached: cached, truth: truth(ctx)}}
  end

  defp kept_case(ctx, {name, files, change, dropped}) do
    files =
      start_files(ctx, files, if(Map.has_key?(files, "lib/app.ex"), do: [mod: true], else: []))

    commit!(ctx.root, files, true)
    no_coverage_index(ctx)
    first = run(ctx)

    added =
      case change.(files) do
        {:untracked, added} ->
          untracked!(ctx.root, added)

        changed ->
          commit!(ctx.root, changed)
          []
      end

    cached = run(ctx)
    Enum.each(added, &File.rm!/1)
    {name, %{first: first, cached: cached, dropped: dropped}}
  end

  # Files written but not committed, one outside the project too: their paths.
  defp untracked!(root, files) do
    for {file, content} <- files do
      path = Path.expand(file, root)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, content)
      path
    end
  end

  # The cases share one copy: a coverage index an earlier case left is not probed again
  # after a doc-only change (filed apart from HOL-610), so each case starts with none.
  defp no_coverage_index(ctx),
    do: File.rm_rf!(Layout.coverage_index_file(Store.root(ctx.root)))

  defp start_files(ctx, files, opts) do
    files
    |> Map.put_new("test/a_test.exs", @test_a)
    |> Map.put_new("test/test_helper.exs", "ExUnit.start()\n")
    |> Map.put("mix.exs", mix_exs(ctx.mix, opts))
  end

  # What Mimic.copy/1 does to a module of the project in test_helper.exs: compiles it again
  # under its name, while the tests load.
  defp mimic(ctx) do
    files =
      start_files(
        ctx,
        %{
          "test/test_helper.exs" => """
          ExUnit.start()
          Code.put_compiler_option(:ignore_module_conflict, true)
          Module.create(A.Helper, quote(do: def(x, do: 1)), Macro.Env.location(__ENV__))
          """,
          "lib/helper.ex" => "defmodule A.Helper do\n  def x, do: 1\nend\n",
          "lib/a.ex" => "defmodule A do\n  def big?(n), do: n > 4 + A.Helper.x()\nend\n",
          ".juggernaut.exs" => ~s([core: ["lib/**"], exclude: ["lib/helper.ex"]]\n)
        },
        []
      )

    commit!(ctx.root, files, true)
    first = run(ctx)
    %{first: first, second: run(ctx)}
  end

  # A new module with its test: the older results are reused, and the run after it misses
  # nothing.
  defp new_module(ctx) do
    commit!(
      ctx.root,
      start_files(ctx, %{"lib/a.ex" => "defmodule A do\n  def big?(n), do: n > 5\nend\n"}, []),
      true
    )

    first = run(ctx)

    commit!(ctx.root, %{
      "lib/c.ex" => "defmodule C do\n  def small?(n), do: n < 3\nend\n",
      "test/c_test.exs" =>
        "defmodule CTest do\n  use ExUnit.Case\n\n  test \"small?\" do\n    assert C.small?(1)\n    refute C.small?(3)\n  end\nend\n"
    })

    added = run(ctx)
    %{first: first, added: added, next: run(ctx)}
  end

  # The cost of a new module whose test builds its struct as the test file loads: the start
  # now runs its `__struct__`, so the run that adds it writes under a new start, and the
  # next run measures again every result but those, and says why.
  defp new_struct_module(ctx) do
    commit!(
      ctx.root,
      start_files(ctx, %{"lib/a.ex" => "defmodule A do\n  def big?(n), do: n > 7\nend\n"}, []),
      true
    )

    first = run(ctx)

    commit!(ctx.root, %{
      "lib/c.ex" =>
        "defmodule C do\n  defstruct n: 1\n\n  def small?(%C{n: n}), do: n < 3\nend\n",
      "test/c_test.exs" =>
        "defmodule CTest do\n  use ExUnit.Case\n\n  test \"small?\" do\n    assert C.small?(%C{})\n    refute C.small?(%C{n: 3})\n  end\nend\n"
    })

    added = run(ctx)
    %{first: first, added: added, next: run(ctx)}
  end

  # The cost of a struct a test builds: `%A.Cart{}` in a test compiles as the test file
  # loads, so the struct's module is part of the start, and a new field of it drops every
  # cached result (the guide says so).
  defp struct_field(ctx) do
    cart = "defmodule A.Cart do\n  defstruct items: []\nend\n"

    test_cart = """
    defmodule CartTest do
      use ExUnit.Case

      test "empty" do
        assert %A.Cart{}.items == []
      end
    end
    """

    files =
      start_files(
        ctx,
        %{
          "lib/a.ex" => "defmodule A do\n  def big?(n), do: n > 6\nend\n",
          "lib/cart.ex" => cart,
          "test/cart_test.exs" => test_cart
        },
        []
      )

    commit!(ctx.root, files, true)
    first = run(ctx)

    commit!(ctx.root, %{
      "lib/cart.ex" => String.replace(cart, "items: []", "items: [], note: nil")
    })

    %{first: first, cached: run(ctx)}
  end

  # The cost of a doctest: `doctest D` reads D as the test file loads, so D is part of the
  # start, and a new function in it drops every cached result (the guide says so).
  defp doctest_new_function(ctx) do
    files =
      start_files(
        ctx,
        Map.put(
          doctested(@doc_d, "doctest D"),
          "lib/a.ex",
          "defmodule A do\n  def big?(n), do: n > 8\nend\n"
        ),
        []
      )

    commit!(ctx.root, files, true)
    first = run(ctx)

    commit!(ctx.root, %{
      "lib/d.ex" =>
        String.replace(
          @doc_d,
          "  def double(n), do: n * 2\n",
          "  def double(n), do: n * 2\n\n  def triple(n), do: n * 3\n"
        )
    })

    %{first: first, cached: run(ctx)}
  end

  # HOL-610, round 5: a module with an `@on_load` function loads after the app starts, as
  # it does without the start's record: `{case, files}`, each run once.
  defp onload_runs(ctx) do
    table = fn load ->
      """
      defmodule A.Table do
        @on_load :load

        def load do
          :persistent_term.put({A, :limit}, #{load})
          :ok
        end

        def limit, do: :persistent_term.get({A, :limit})
      end
      """
    end

    app = fn start ->
      """
      defmodule A.App do
        use Application

        def start(_type, _args) do
          #{start}
          Supervisor.start_link([], strategy: :one_for_one)
        end
      end
      """
    end

    a = "defmodule A do\n  def big?(n), do: n > A.Table.limit()\nend\n"

    [
      # The app's start uses the module first: its `@on_load` function runs as the app
      # starts, where the boot set is recorded, so its mutants are covered.
      {:onload_bootset,
       %{
         "lib/app.ex" => app.("_ = A.Table.limit()"),
         "lib/table.ex" => table.("4 + 1"),
         "lib/a.ex" => a,
         ".juggernaut.exs" => ~s([core: ["lib/**"], exclude: ["lib/app.ex"]]\n)
       }},
      # The `@on_load` function reads what the app's start set.
      {:onload_after_start,
       %{
         "lib/app.ex" => app.("Application.put_env(:stale_cache, :limit, 5)"),
         "lib/table.ex" => table.("Application.get_env(:stale_cache, :limit)"),
         "lib/a.ex" => a,
         ".juggernaut.exs" => ~s([core: ["lib/**"], exclude: ["lib/app.ex", "lib/table.ex"]]\n)
       }},
      # HOL-610, round 6: the `@on_load` function reads what the test helper set, as under
      # `mix test` the module loads on first use, after the helper.
      {:onload_after_helper,
       %{
         "test/test_helper.exs" =>
           "ExUnit.start()\nApplication.put_env(:stale_cache, :limit, 5)\n",
         "lib/table.ex" => table.("Application.get_env(:stale_cache, :limit)"),
         "lib/a.ex" => a,
         ".juggernaut.exs" => ~s([core: ["lib/**"], exclude: ["lib/table.ex"]]\n)
       }}
    ]
    |> Map.new(fn {name, files} ->
      opts = if Map.has_key?(files, "lib/app.ex"), do: [mod: true], else: []
      commit!(ctx.root, start_files(ctx, files, opts), true)

      {name, attempt(fn -> run(ctx) end)}
    end)
  end

  # The server's warm path: one pool serves each run while `Juggernaut.Server.pool_key/1`
  # stays the same, as the server keeps it; then something the workers' start read changes.
  # `{case, mix.exs options, files, the edit}`.
  defp warm_cases do
    limits = %{
      "lib/app.ex" => @app,
      "lib/server.ex" => @server,
      "lib/limits.ex" => @limits,
      "lib/a.ex" => @term_a,
      ".juggernaut.exs" => @started_only
    }

    limits10 = %{"lib/limits.ex" => String.replace(@limits, "5", "10")}

    [
      # A module whose function ran at start is edited: its beam changes.
      {:code, [mod: true], limits, limits10},
      # The same, with a test that leaves the VM's working directory elsewhere.
      {:cwd, [mod: true],
       Map.put(limits, "test/a_test.exs", """
       defmodule ATest do
         use ExUnit.Case

         setup_all do
           File.cd!(System.tmp_dir!())
           :ok
         end

         test "big?" do
           assert A.big?(11)
           refute A.big?(5)
         end
       end
       """), limits10},
      # init/1 reads a file under priv/ at run time: no beam changes.
      {:priv, [mod: true],
       %{
         "lib/app.ex" => @app,
         "lib/server.ex" => @server_priv,
         "priv/limit.txt" => "5\n",
         "lib/a.ex" => @term_a,
         ".juggernaut.exs" => @started_only
       }, %{"priv/limit.txt" => "10\n"}},
      # The test helper reads a data file under the test paths.
      {:test_data, [],
       %{
         "test/test_helper.exs" =>
           "ExUnit.start()\nApplication.put_env(:stale_cache, :limit, \"test/limit.txt\" |> File.read!() |> String.trim() |> String.to_integer())\n",
         "test/limit.txt" => "5\n",
         "lib/a.ex" => @env_a
       }, %{"test/limit.txt" => "10\n"}},
      # A path dependency inside the repository starts first and sets the term.
      {:path_dep, [deps: ~s({:shared, path: "shared"},)],
       %{
         "shared/mix.exs" => """
         defmodule Shared.MixProject do
           use Mix.Project

           def project, do: [app: :shared, version: "0.1.0", elixir: "~> 1.20", deps: []]

           def application, do: [mod: {Shared.App, []}]
         end
         """,
         "shared/lib/app.ex" => """
         defmodule Shared.App do
           use Application

           def start(_type, _args) do
             :persistent_term.put({A, :limit}, Shared.Limits.initial())
             Supervisor.start_link([], strategy: :one_for_one)
           end
         end
         """,
         "shared/lib/limits.ex" => "defmodule Shared.Limits do\n  def initial, do: 5\nend\n",
         "lib/a.ex" => @term_a
       },
       %{"shared/lib/limits.ex" => "defmodule Shared.Limits do\n  def initial, do: 10\nend\n"}},
      # HOL-610, round 5: what a test file compiled in at start. Each edit makes a test
      # weaker, so a worker that kept the old test file would kill more than the truth.
      # A doctest example edited: only the module's docs change, not its code.
      {:doctest_example, [], doctested(@doc_d, "doctest D"),
       %{"lib/d.ex" => String.replace(@doc_d, "D.double(3)\n      6", "D.double(0)\n      0")}},
      # A doctest example removed, with a weaker one kept.
      {:doctest_removed, [], doctested(@doc_d2, "doctest D"),
       %{"lib/d.ex" => String.replace(@doc_d2, "      iex> D.double(3)\n      6\n\n", "")}},
      # The macro, struct_default and compile_call cases guard the boot footprint's route: the
      # module's function also runs as the worker starts, so they recycled before round 5.
      # A macro a test file calls.
      {:macro, [],
       %{
         "lib/m.ex" => "defmodule M do\n  defmacro low, do: 5\nend\n",
         "lib/a.ex" => @plain_a,
         "test/a_test.exs" => low_test("require M", "M.low()"),
         ".juggernaut.exs" => ~s([core: ["lib/**"], exclude: ["lib/m.ex"]]\n)
       }, %{"lib/m.ex" => "defmodule M do\n  defmacro low, do: 0\nend\n"}},
      # A default of a struct a test file builds.
      {:struct_default, [],
       %{
         "lib/s.ex" => "defmodule S do\n  defstruct low: 5\nend\n",
         "lib/a.ex" => @plain_a,
         "test/a_test.exs" => low_test("", "%S{}.low"),
         ".juggernaut.exs" => ~s([core: ["lib/**"], exclude: ["lib/s.ex"]]\n)
       }, %{"lib/s.ex" => "defmodule S do\n  defstruct low: 0\nend\n"}},
      # A function a test file calls as it compiles (`@low L.low()`).
      {:compile_call, [],
       %{
         "lib/l.ex" => "defmodule L do\n  def low, do: 5\nend\n",
         "lib/a.ex" => @plain_a,
         "test/a_test.exs" => low_test("@low L.low()", "@low"),
         ".juggernaut.exs" => ~s([core: ["lib/**"], exclude: ["lib/l.ex"]]\n)
       }, %{"lib/l.ex" => "defmodule L do\n  def low, do: 0\nend\n"}},
      # An `@on_load` function calls another module, which is edited.
      {:onload_warm, [],
       %{
         "lib/table.ex" => """
         defmodule A.Table do
           @on_load :load

           def load do
             :persistent_term.put({A, :limit}, A.Limits.initial())
             :ok
           end
         end
         """,
         "lib/limits.ex" => @limits,
         "lib/a.ex" => @term_a,
         ".juggernaut.exs" => ~s([core: ["lib/**"], exclude: ["lib/table.ex", "lib/limits.ex"]]\n)
       }, limits10},
      # A setup step of the test alias runs a script under priv/.
      {:seed_script, [aliases: ~s(["run priv/seed.exs", "test"])],
       %{
         "priv/seed.exs" => "Application.put_env(:stale_cache, :limit, 5)\n",
         "lib/a.ex" => @env_a
       }, %{"priv/seed.exs" => "Application.put_env(:stale_cache, :limit, 10)\n"}},
      # HOL-610, round 6: a module added after the worker started, as an extract-module
      # refactor adds one. Saved first unused; one save later A calls it; then it is edited.
      {:new_module_two_saves, [],
       %{"lib/a.ex" => @plain_a, ".juggernaut.exs" => @scope_n, "test/a_test.exs" => @gate_test},
       [%{"lib/n.ex" => @n1}, %{"lib/a.ex" => @n_a}, %{"lib/n.ex" => @n2}]},
      # Added and called in one save, out of scope.
      {:new_module_gate, [],
       %{"lib/a.ex" => @plain_a, ".juggernaut.exs" => @scope_n, "test/a_test.exs" => @gate_test},
       [%{"lib/n.ex" => @n1, "lib/a.ex" => @n_a}, %{"lib/n.ex" => @n2}]},
      # Added and called in one save, in scope.
      {:new_module_all_gate, [], %{"lib/a.ex" => @plain_a, "test/a_test.exs" => @gate_test},
       [%{"lib/n.ex" => @n1, "lib/a.ex" => @n_a}, %{"lib/n.ex" => @n2}]},
      # A module deleted while A still calls it: a fresh run fails with every mutant off.
      {:removed_module, [],
       %{
         "lib/old.ex" => "defmodule Old do\n  def limit, do: 5\nend\n",
         "lib/a.ex" => "defmodule A do\n  def big?(n), do: n > Old.limit()\nend\n",
         ".juggernaut.exs" => ~s([core: ["lib/**"], exclude: ["lib/old.ex"]]\n)
       }, %{"lib/old.ex" => :delete}},
      # A document a test file doctests on a path built as it loads, edited.
      {:doctest_file_wild, [],
       doctested_file(
         "docs/d.md",
         "for f <- Path.wildcard(\"docs/*.md\"), do: doctest_file(f)"
       ), weaker_example(doctested_file("docs/d.md", ""), "docs/d.md")},
      {:doctest_file_attr, [],
       doctested_file("docs/d.md", "@docs Path.join(\"docs\", \"d.md\")\n  doctest_file @docs"),
       weaker_example(doctested_file("docs/d.md", ""), "docs/d.md")},
      # HOL-610, round 7: N moved out of lib/a.ex, its code unchanged, then edited. A warm
      # worker keeps N loaded from the old file.
      {:moved_module, [],
       %{
         "lib/a.ex" => @n_a <> "\n" <> @n1,
         "test/a_test.exs" => @gate_test
       }, [%{"lib/a.ex" => @n_a, "lib/n.ex" => @n1}, %{"lib/n.ex" => @n2}]},
      # A persisted attribute edited, the code unchanged: the beam's md5 is the same.
      {:persisted_attr, [],
       %{
         "lib/a.ex" => @n_a,
         "lib/n.ex" => @n_attr0,
         ".juggernaut.exs" => @scope_n,
         "test/a_test.exs" => @gate_test
       }, %{"lib/n.ex" => String.replace(@n_attr0, "@tweak 0", "@tweak 5")}},
      # A `doctest` tag no doctest made (`@tag doctest: 1`): the boot must not crash.
      {:doctest_tag, [],
       %{
         "lib/a.ex" => @plain_a,
         "test/a_test.exs" =>
           String.replace(@gate_test, "  test \"big?\"", "  @tag doctest: 1\n  test \"big?\"")
       }, %{"lib/a.ex" => String.replace(@plain_a, "def big?", "# edited\n  def big?")}}
    ]
  end

  defp warm_case(ctx, {name, opts, files, edit}) do
    commit!(ctx.root, start_files(ctx, files, opts), true)
    no_coverage_index(ctx)
    {:ok, agent} = Agent.start(fn -> nil end)

    # A new pool when the key changes, as `Juggernaut.Server` starts one.
    provider = fn request ->
      key = Juggernaut.Server.pool_key(request)

      Agent.get_and_update(
        agent,
        fn
          {pid, ^key, _fresh} ->
            {{:ok, pid, :reused}, {pid, key, :reused}}

          old ->
            stop_pool(old)
            {:ok, opts} = Engine.pool_options(request, 1)
            {:ok, pid} = Pool.start_link(opts)
            {{:ok, pid, :fresh}, {pid, key, :fresh}}
        end,
        :infinity
      )
    end

    warm = Map.put(ctx, :pool, provider)
    first = run(warm)

    # An edit, or saves in turn, each run warm; the last run is the one compared.
    edited =
      edit
      |> List.wrap()
      |> Enum.map(fn step ->
        commit!(ctx.root, step)
        attempt(fn -> run(warm) end)
      end)
      |> List.last()

    {pool, _key, provided} = Agent.get(agent, & &1)
    alive? = Process.alive?(pool)
    # The pool is linked to the agent, so it stops with it; the cold run waits for that.
    ref = Process.monitor(pool)
    Agent.stop(agent, :shutdown)
    assert_receive {:DOWN, ^ref, :process, ^pool, _reason}, 60_000

    {name,
     %{
       first: first,
       edited: edited,
       pool_alive?: alive?,
       provided: provided,
       cold: attempt(fn -> run(ctx) end),
       truth: attempt(fn -> truth(ctx) end)
     }}
  end

  # A run that ends in an error gives no summary: kept as the error, for its test.
  defp attempt(run) do
    run.()
  rescue
    error in ExUnit.AssertionError -> {:error, error.message}
  end

  defp stop_pool(nil), do: :ok

  defp stop_pool({pid, _key, _provided}) do
    ref = Process.monitor(pid)
    Process.unlink(pid)
    Supervisor.stop(pid, :shutdown)
    assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 60_000
  end

  defp mix_exs(mix, opts) do
    mix =
      if opts[:mod],
        do:
          String.replace(
            mix,
            "def application, do: [extra_applications: [:logger]]",
            "def application, do: [mod: {A.App, []}, extra_applications: [:logger]]"
          ),
        else: mix

    mix =
      if opts[:aliases],
        do: String.replace(mix, "deps: [", "aliases: [test: #{opts[:aliases]}],\n      deps: ["),
        else: mix

    if opts[:deps], do: String.replace(mix, "deps: [", "deps: [#{opts[:deps]} "), else: mix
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

      if text == :delete do
        File.rm!(path)
      else
        File.mkdir_p!(Path.dirname(path))
        File.write!(path, text)
      end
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
    run(Map.delete(ctx, :pool), ["--no-cache"])
  end

  defp run(ctx, argv \\ []) do
    argv = ["--full" | argv] ++ ~w(--workers 2 --format agent --seed 7)
    code = CLI.run(Mix.Tasks.Juggernaut, argv, Map.delete(ctx, :mix))
    [json] = drain(:info)
    errors = drain(:error)
    document = Jason.decode!(json)
    document["summary"] || flunk("the run gave no summary: #{json} #{inspect(errors)}")
    %{code: code, summary: document["summary"]}
  end

  defp drain(kind) do
    receive do
      {:mix_shell, ^kind, [message]} -> [message | drain(kind)]
    after
      0 -> []
    end
  end

  defp miss(0), do: %{}
  defp miss(dropped), do: %{"code" => dropped}

  defp counts(run), do: Map.drop(run.summary["counts"], ["reused"])
  # What the cache answered: the results a gate reused and the kills it measured again
  # (HOL-610: a gate reuses no kill).
  defp reused(run) do
    verify = run.summary["reused"]["verify"] || %{}
    run.summary["counts"]["reused"] + Map.get(verify, "remeasured", 0)
  end

  # The change made a difference, and the cached run saw it as a fresh one does.
  defp assert_truth(%{first: first, cached: cached, truth: truth}) do
    refute counts(first) == counts(truth)
    assert counts(cached) == counts(truth)
    assert {cached.code, cached.summary["verdict"]} == {truth.code, truth.summary["verdict"]}
  end

  for name <- [
        :app_started,
        :compile_time,
        :use_injects_init,
        :on_load,
        :on_load_callee,
        :onload_chain,
        :setup_task,
        :setup_starts_app,
        :test_file_body,
        :test_module_on_load,
        :test_sibling_use,
        :test_alias_as_use,
        :test_elixir_prefix_use,
        :test_name_sibling,
        :load_reads_document,
        :test_name_put,
        :unquote_put,
        :setup_unquote_put,
        :alias_as_twice,
        :doctest_example_changed,
        :doctest_example_removed,
        :doctest_moduledoc,
        :doctest_other_module,
        :doctest_import,
        :doctest_file_named,
        :doctest_file_wild,
        :doctest_file_attr,
        :doctest_file_new_doc
      ] do
    test "an edit to what ran as the workers started is measured: #{name}", %{cases: cases} do
      assert_truth(cases[unquote(name)])
    end
  end

  for name <- [
        :function_added_elsewhere,
        :attribute_added_elsewhere,
        :clause_added_to_a_server,
        :doc_edit_of_a_doctested_module,
        :doctest_reach,
        :root_untracked,
        :parent_untracked
      ] do
    test "an edit to nothing that ran keeps the results it does not touch: #{name}",
         %{kept: kept} do
      %{first: first, cached: cached, dropped: dropped} = kept[unquote(name)]
      # Every earlier scored result is reused but those of the tests that ran code of the
      # edited file (its outline changed): no edit drops the whole cache. A new function
      # brings mutants of its own, which no test covers.
      scored = counts(first)["killed"] + counts(first)["survived"]
      assert cached.summary["reused"]["miss"]["mutants"] == miss(dropped)
      assert reused(cached) == scored - dropped

      assert Map.take(counts(cached), ~w(killed survived)) ==
               Map.take(counts(first), ~w(killed survived))

      assert cached.summary["reused"]["miss"]["globals"] == nil
    end
  end

  test "a module of the project compiled again as the tests load still lets the cache work",
       %{mimic: mimic} do
    assert mimic.first.summary["cache_written"]["written"]
    assert reused(mimic.second) == mimic.second.summary["counts"]["mutants"]
  end

  test "a new module with its test drops no older result, then or on the next run",
       %{new_module: runs} do
    assert reused(runs.added) == runs.first.summary["counts"]["mutants"]
    assert reused(runs.next) == runs.next.summary["counts"]["mutants"]
  end

  test "a new module whose test builds its struct makes the next run measure again, and say why",
       %{new_struct_module: runs} do
    assert reused(runs.added) == runs.first.summary["counts"]["mutants"]
    assert reused(runs.next) < runs.next.summary["counts"]["mutants"]

    assert runs.next.summary["reused"]["miss"]["globals"] =~
             "the last run that wrote the cache started it over"
  end

  test "a module whose @on_load function runs as the app starts has its mutants covered",
       %{onload: onload} do
    assert %{summary: summary} = onload.onload_bootset
    assert summary["counts"]["no_coverage"] == 0
    assert summary["counts"]["killed"] > 0
  end

  test "an @on_load function that reads what the app's start set runs after it",
       %{onload: onload} do
    assert %{code: code, summary: summary} = onload.onload_after_start
    assert code in [0, 1]
    assert summary["counts"]["killed"] > 0
  end

  test "an @on_load function that reads what the test helper set runs after it",
       %{onload: onload} do
    assert %{code: code, summary: summary} = onload.onload_after_helper
    assert code in [0, 1]
    assert summary["counts"]["killed"] > 0
  end

  test "a module deleted under a warm pool is gone for the next run, as for a fresh one",
       %{warm: warm} do
    warm = warm[:removed_module]
    assert warm.pool_alive?
    assert %{code: 0} = warm.first

    for run <- [warm.edited, warm.cold, warm.truth] do
      assert {:error, message} = run
      assert message =~ ~s("exit_code":3)
      assert message =~ "Old.limit/0 is undefined"
    end
  end

  test "a new function in a doctested module measures every mutant again, and says why",
       %{doctest_new_function: runs} do
    assert runs.first.summary["cache_written"]["written"]
    assert reused(runs.cached) == 0

    assert runs.cached.summary["reused"]["miss"]["globals"] ==
             "the code that ran as the workers started changed: lib/d.ex"
  end

  test "a new field of a struct a test builds measures every mutant again, and says why",
       %{struct_field: runs} do
    assert runs.first.summary["cache_written"]["written"]
    assert reused(runs.cached) == 0

    assert runs.cached.summary["reused"]["miss"]["globals"] ==
             "the code that ran as the workers started changed: lib/cart.ex"
  end

  for name <- [
        :code,
        :cwd,
        :priv,
        :test_data,
        :path_dep,
        :seed_script,
        :doctest_example,
        :doctest_removed,
        :macro,
        :struct_default,
        :compile_call,
        :onload_warm,
        :new_module_two_saves,
        :new_module_gate,
        :new_module_all_gate,
        :doctest_file_wild,
        :doctest_file_attr
      ] do
    test "a warm pool whose start changed (#{name}) starts again, and records the truth",
         %{warm: warm} do
      warm = warm[unquote(name)]
      assert warm.pool_alive?
      assert_writes(warm)
      assert counts(warm.edited) == counts(warm.truth)
      assert counts(warm.cold) == counts(warm.truth)

      assert {warm.cold.code, warm.cold.summary["verdict"]} ==
               {warm.truth.code, warm.truth.summary["verdict"]}

      refute counts(warm.first) == counts(warm.truth)
    end
  end

  # HOL-610, round 7: a warm run reads the cache and never writes it; a pool booted fresh
  # for a run writes as a cold run does. Each run's write is that of its pool.
  defp assert_writes(warm) do
    assert warm.first.summary["cache_written"]["written"]

    case warm.provided do
      :reused ->
        assert warm.edited.summary["cache_written"] == %{
                 "entries" => 0,
                 "reason" => "a warm run does not write the cache",
                 "written" => false
               }

      :fresh ->
        refute warm.edited.summary["cache_written"]["reason"] ==
                 "a warm run does not write the cache"
    end
  end

  # Routes a warm worker still measures on old state (a module moved between files with its
  # code unchanged, a persisted attribute edited), and a tag no doctest made: the warm run
  # writes nothing, so the cold run after it gives the truth.
  for name <- [:moved_module, :persisted_attr, :doctest_tag] do
    test "a warm run that may measure on old state writes nothing (#{name})", %{warm: warm} do
      warm = warm[unquote(name)]
      assert warm.pool_alive?
      assert warm.provided == :reused
      assert_writes(warm)
      assert counts(warm.cold) == counts(warm.truth)

      assert {warm.cold.code, warm.cold.summary["verdict"]} ==
               {warm.truth.code, warm.truth.summary["verdict"]}
    end
  end
end
