defmodule Juggernaut.Peer.CompileTraceTest do
  # The compiler's tracers are VM-wide.
  use Juggernaut.UnitCase, async: false

  # Sets the compile tracer a worker loads its test files under: left out of Juggernaut's
  # own mutation runs (test_helper.exs), as the other worker-side harness tests are.
  @moduletag :harness
  @moduletag :tmp

  alias Juggernaut.Cache.CompileInputs
  alias Juggernaut.Cache.Footprint
  alias Juggernaut.Peer.CompileTrace

  @sources %{
    CompileInputs => "lib/juggernaut/cache/compile_inputs.ex",
    Footprint => "lib/juggernaut/cache/footprint.ex",
    Juggernaut.Cache.Inputs => "lib/juggernaut/cache/inputs.ex",
    Juggernaut.Cache.Shard => "lib/juggernaut/cache/shard.ex"
  }

  defp load!(dir, name, source) do
    path = Path.join(dir, name)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, source)
    {:ok, _modules, _warnings} = Kernel.ParallelCompiler.require([path], return_diagnostics: true)
    path
  end

  test "a test file's compile-time references to project modules, with its external resources",
       %{tmp_dir: dir} do
    tracers = CompileTrace.start()
    n = System.unique_integer([:positive])

    try do
      load!(dir, "test/a_test.exs", """
      defmodule JgTraceA#{n} do
        @external_resource "STANDARDS.md"
        @key Juggernaut.Cache.Footprint.key(A, :f, 1)
        def built, do: %Juggernaut.Cache.CompileInputs{}
        def at_run_time, do: Juggernaut.Cache.Shard.dir("p", "g")
        def key, do: @key
      end
      """)

      load!(dir, "test/b_test.exs", """
      defmodule JgTraceB#{n} do
        require Logger
        # A module named in the body, as `doctest Mod` names it.
        {:module, _} = Code.ensure_loaded(Juggernaut.Cache.Inputs)
        def f, do: Logger.debug("x")
      end
      """)
    after
      CompileTrace.stop(tracers)
    end

    assert Code.get_compiler_option(:tracers) == tracers

    assert CompileTrace.collected(dir, @sources) == %{
             graph: %{
               "test/a_test.exs" => %{
                 "lib/juggernaut/cache/compile_inputs.ex" => "export",
                 "lib/juggernaut/cache/footprint.ex" => "compile"
               },
               "test/b_test.exs" => %{"lib/juggernaut/cache/inputs.ex" => "export"}
             },
             externals: %{"test/a_test.exs" => [Path.expand("STANDARDS.md")]}
           }
  end

  test "a compile reference wins over an export one to the same file", %{tmp_dir: dir} do
    tracers = CompileTrace.start()
    n = System.unique_integer([:positive])

    try do
      load!(dir, "test/c_test.exs", """
      defmodule JgTraceC#{n} do
        @struct %Juggernaut.Cache.CompileInputs{}
        @of Juggernaut.Cache.CompileInputs.of(@struct, [])
        def of, do: @of
      end
      """)
    after
      CompileTrace.stop(tracers)
    end

    assert %{
             graph: %{
               "test/c_test.exs" => %{"lib/juggernaut/cache/compile_inputs.ex" => "compile"}
             }
           } =
             CompileTrace.collected(dir, @sources)
  end

  test "sources/2 names each loaded module's source under the root" do
    root = File.cwd!()
    sources = CompileTrace.sources([CompileInputs, Enum], root)
    assert sources == %{CompileInputs => "lib/juggernaut/cache/compile_inputs.ex"}
  end

  # HOL-610, round 4: `doctest Mod` builds its tests from Mod's docs as the test file
  # compiles, so any change to Mod's file (an example edited, removed) changes the tests.
  # Round 5: a `"doctest"` reference, not a `"compile"` one, as Mod's code does not run then.
  test "a module a test file doctests is a doctest reference of it", %{tmp_dir: dir} do
    n = System.unique_integer([:positive])
    file = Path.join(dir, "test/d_test.exs")

    tests = [
      %ExUnit.Test{
        name: :"doctest Inputs.new/8 (1)",
        tags: %{file: file, doctest: Juggernaut.Cache.Inputs}
      },
      %ExUnit.Test{name: :"test other", tags: %{file: file}}
    ]

    {:module, module, _binary, _term} =
      Module.create(
        :"JgTraceDoc#{n}",
        quote(do: def(__ex_unit__, do: %ExUnit.TestModule{tests: unquote(Macro.escape(tests))})),
        Macro.Env.location(__ENV__)
      )

    tracers = CompileTrace.start()
    CompileTrace.stop(tracers)
    assert CompileTrace.doctests([module]) == :ok

    assert CompileTrace.collected(dir, @sources) == %{
             graph: %{"test/d_test.exs" => %{"lib/juggernaut/cache/inputs.ex" => "doctest"}},
             externals: %{}
           }
  end

  # HOL-610, round 6: one source referenced both ways keeps the stronger kind: a compile
  # reference over a doctest one, a doctest one over an export one.
  test "a doctest reference loses to a compile one and wins over an export one",
       %{tmp_dir: dir} do
    n = System.unique_integer([:positive])
    tracers = CompileTrace.start()

    {compiled, exported} =
      try do
        {load!(dir, "test/c_test.exs", """
         defmodule JgTraceCD#{n} do
           @of Juggernaut.Cache.CompileInputs.of(%Juggernaut.Cache.CompileInputs{}, [])
           def of, do: @of
         end
         """),
         load!(dir, "test/e_test.exs", """
         defmodule JgTraceED#{n} do
           def new, do: %Juggernaut.Cache.CompileInputs{}
         end
         """)}
      after
        CompileTrace.stop(tracers)
      end

    tests = [
      %ExUnit.Test{name: :"doctest c", tags: %{file: compiled, doctest: CompileInputs}},
      %ExUnit.Test{name: :"doctest e", tags: %{file: exported, doctest: CompileInputs}}
    ]

    {:module, module, _binary, _term} =
      Module.create(
        :"JgTraceDocCD#{n}",
        quote(do: def(__ex_unit__, do: %ExUnit.TestModule{tests: unquote(Macro.escape(tests))})),
        Macro.Env.location(__ENV__)
      )

    assert CompileTrace.doctests([module]) == :ok

    assert %{
             graph: %{
               "test/c_test.exs" => %{"lib/juggernaut/cache/compile_inputs.ex" => "compile"},
               "test/e_test.exs" => %{"lib/juggernaut/cache/compile_inputs.ex" => "doctest"}
             }
           } = CompileTrace.collected(dir, @sources)
  end

  # HOL-610, round 6: `doctest_file` tags its tests with the document's path, which may be
  # built as the file loads (a wildcard, an attribute): an external resource of the file.
  test "a document a test file doctests is an external resource of it", %{tmp_dir: dir} do
    n = System.unique_integer([:positive])
    file = Path.join(dir, "test/d_test.exs")
    tests = [%ExUnit.Test{name: :"doctest d.md (1)", tags: %{file: file, doctest: "docs/d.md"}}]

    {:module, module, _binary, _term} =
      Module.create(
        :"JgTraceDocFile#{n}",
        quote(do: def(__ex_unit__, do: %ExUnit.TestModule{tests: unquote(Macro.escape(tests))})),
        Macro.Env.location(__ENV__)
      )

    tracers = CompileTrace.start()
    CompileTrace.stop(tracers)
    assert File.cd!(dir, fn -> CompileTrace.doctests([module]) end) == :ok

    assert CompileTrace.collected(dir, @sources) == %{
             graph: %{},
             externals: %{"test/d_test.exs" => ["docs/d.md"]}
           }
  end

  # HOL-610, round 7: a `doctest` tag a test sets itself (`@tag doctest: 1`) names neither
  # a module nor a document.
  test "a doctest tag that is neither a module nor a path is left out", %{tmp_dir: dir} do
    n = System.unique_integer([:positive])
    file = Path.join(dir, "test/a_test.exs")

    tests =
      for value <- [1, {:a, 1}, ~c"docs/d.md"],
          do: %ExUnit.Test{name: :"test #{inspect(value)}", tags: %{file: file, doctest: value}}

    {:module, module, _binary, _term} =
      Module.create(
        :"JgTraceDocTag#{n}",
        quote(do: def(__ex_unit__, do: %ExUnit.TestModule{tests: unquote(Macro.escape(tests))})),
        Macro.Env.location(__ENV__)
      )

    tracers = CompileTrace.start()
    CompileTrace.stop(tracers)
    assert CompileTrace.doctests([module]) == :ok
    assert CompileTrace.collected(dir, @sources) == %{graph: %{}, externals: %{}}
  end
end
