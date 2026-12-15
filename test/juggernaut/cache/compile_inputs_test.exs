defmodule Juggernaut.Cache.CompileInputsTest do
  @moduledoc """
  The compile-time inputs of the files a cached result rests on (HOL-183): what Mix
  would recompile a file for, and the external resources of those files.
  """
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Cache.CompileInputs

  defp inputs(graph, externals \\ %{}), do: CompileInputs.new(graph, externals)

  test "a file with no compile-time dependency has no input" do
    t = inputs(%{"lib/a.ex" => %{"lib/b.ex" => "runtime"}, "lib/b.ex" => %{}})
    assert CompileInputs.of(t, ["lib/a.ex"]) == {[], []}
  end

  test "a compile-time dependency counts with everything it reaches, at any label" do
    # A uses a macro of B; B calls C at run time, so C runs while A compiles; C's struct
    # comes from D.
    t =
      inputs(%{
        "lib/a.ex" => %{"lib/b.ex" => "compile"},
        "lib/b.ex" => %{"lib/c.ex" => "runtime"},
        "lib/c.ex" => %{"lib/d.ex" => "export"},
        "lib/d.ex" => %{},
        "lib/e.ex" => %{"lib/a.ex" => "runtime"}
      })

    assert CompileInputs.of(t, ["lib/a.ex"]) == {["lib/b.ex", "lib/c.ex", "lib/d.ex"], []}
  end

  test "an export dependency counts its exports, with its own compile-time inputs whole, not its run-time calls" do
    # A builds %B{}; B's struct default comes from C at compile time; B calls E at run time.
    t =
      inputs(%{
        "lib/a.ex" => %{"lib/b.ex" => "export"},
        "lib/b.ex" => %{"lib/c.ex" => "compile", "lib/e.ex" => "runtime"},
        "lib/c.ex" => %{},
        "lib/e.ex" => %{}
      })

    assert CompileInputs.of(t, ["lib/a.ex"]) == {["lib/c.ex"], ["lib/b.ex"]}
  end

  # HOL-610, round 5: `doctest D` builds tests from D's docs: D's file counts whole, with
  # what D compiles in, not what D calls when it runs, which the footprint holds.
  test "a doctest dependency counts the file whole, with its own compile-time inputs only" do
    t =
      inputs(%{
        "test/d_test.exs" => %{"lib/d.ex" => "doctest"},
        "lib/d.ex" => %{"lib/m.ex" => "compile", "lib/s.ex" => "export", "lib/e.ex" => "runtime"},
        "lib/m.ex" => %{},
        "lib/s.ex" => %{},
        "lib/e.ex" => %{}
      })

    assert CompileInputs.of(t, ["test/d_test.exs"]) == {["lib/d.ex", "lib/m.ex"], ["lib/s.ex"]}
  end

  test "cycles end, and a file in its own cycle is its own input" do
    t =
      inputs(%{
        "lib/a.ex" => %{"lib/b.ex" => "compile"},
        "lib/b.ex" => %{"lib/a.ex" => "runtime"},
        "lib/c.ex" => %{"lib/c.ex" => "export"}
      })

    assert CompileInputs.of(t, ["lib/a.ex"]) == {["lib/a.ex", "lib/b.ex"], []}
    assert CompileInputs.of(t, ["lib/c.ex"]) == {[], ["lib/c.ex"]}
  end

  test "the external resources of the file and of its compile-time inputs count" do
    t =
      inputs(
        %{"lib/a.ex" => %{"lib/b.ex" => "compile"}, "lib/b.ex" => %{}, "lib/x.ex" => %{}},
        %{
          "lib/a.ex" => ["priv/a.json"],
          "lib/b.ex" => ["INTRO.md"],
          "lib/x.ex" => ["x.txt"]
        }
      )

    assert CompileInputs.of(t, ["lib/a.ex"]) == {["INTRO.md", "lib/b.ex", "priv/a.json"], []}
  end

  test "several files give the union, and a file the graph does not know gives its resources" do
    t =
      inputs(
        %{
          "lib/a.ex" => %{"lib/b.ex" => "compile"},
          "lib/b.ex" => %{},
          "test/a_test.exs" => %{"lib/c.ex" => "export"},
          "lib/c.ex" => %{}
        },
        %{"test/a_test.exs" => ["STANDARDS.md"], "lib/z.ex" => ["z.txt"]}
      )

    assert CompileInputs.of(t, ["lib/a.ex", "test/a_test.exs", "lib/z.ex", "lib/q.ex"]) ==
             {["STANDARDS.md", "lib/b.ex", "z.txt"], ["lib/c.ex"]}
  end

  test "a resource two files name, or that is itself an input, counts once" do
    t =
      inputs(
        %{"lib/a.ex" => %{"lib/b.ex" => "compile"}, "lib/b.ex" => %{}},
        %{"lib/a.ex" => ["x.txt", "lib/b.ex"], "lib/b.ex" => ["x.txt"]}
      )

    assert CompileInputs.of(t, ["lib/a.ex"]) == {["lib/b.ex", "x.txt"], []}
  end

  test "a compile-time dependency reaches every branch of what it calls" do
    # B calls C and D; C calls E: the walk must keep D while it follows C.
    t =
      inputs(%{
        "lib/a.ex" => %{"lib/b.ex" => "compile"},
        "lib/b.ex" => %{"lib/c.ex" => "runtime", "lib/d.ex" => "runtime"},
        "lib/c.ex" => %{"lib/e.ex" => "runtime"},
        "lib/d.ex" => %{"lib/f.ex" => "runtime"}
      })

    assert CompileInputs.of(t, ["lib/a.ex"]) ==
             {["lib/b.ex", "lib/c.ex", "lib/d.ex", "lib/e.ex", "lib/f.ex"], []}
  end

  test "a file reached both whole and by its exports, or that is a resource, is whole only" do
    # A builds %B{} and uses a macro of C, which calls B: B runs while A compiles.
    t =
      inputs(%{
        "lib/a.ex" => %{"lib/b.ex" => "export", "lib/c.ex" => "compile"},
        "lib/c.ex" => %{"lib/b.ex" => "runtime"},
        "lib/x.ex" => %{"lib/b.ex" => "export"}
      })

    assert CompileInputs.of(t, ["lib/a.ex"]) == {["lib/b.ex", "lib/c.ex"], []}
    assert CompileInputs.of(t, ["lib/x.ex", "lib/c.ex"]) == {[], ["lib/b.ex"]}

    read = inputs(%{"lib/a.ex" => %{"lib/b.ex" => "export"}}, %{"lib/a.ex" => ["lib/b.ex"]})
    assert CompileInputs.of(read, ["lib/a.ex"]) == {["lib/b.ex"], []}
  end

  test "a file two files reach by its exports is an export input of both; the exports are sorted" do
    # More targets than a small map holds, which keeps its keys in order.
    targets = for i <- 1..40, do: "lib/t#{i}.ex"

    t =
      inputs(%{
        "lib/a.ex" => Map.new(targets, &{&1, "export"}),
        "lib/x.ex" => %{"lib/t1.ex" => "export"}
      })

    assert CompileInputs.of(t, ["lib/a.ex", "lib/x.ex"]) == {[], Enum.sort(targets)}
  end

  test "merge/2 joins the project's graph and the test files'" do
    lib = inputs(%{"lib/a.ex" => %{"lib/b.ex" => "compile"}}, %{"lib/a.ex" => ["a.txt"]})

    tests =
      inputs(%{"test/a_test.exs" => %{"lib/a.ex" => "export"}}, %{"test/a_test.exs" => ["t"]})

    assert CompileInputs.of(CompileInputs.merge(lib, tests), ["test/a_test.exs"]) ==
             {["a.txt", "lib/b.ex", "t"], ["lib/a.ex"]}
  end

  test "from_xref/2 reads mix xref graph --format json" do
    json = ~s({"lib/a.ex": {"lib/b.ex": "compile"}, "lib/b.ex": {}})
    assert {:ok, t} = CompileInputs.from_xref(json, %{"lib/b.ex" => ["b.txt"]})
    assert CompileInputs.of(t, ["lib/a.ex"]) == {["b.txt", "lib/b.ex"], []}

    assert {:error, _reason} = CompileInputs.from_xref("not json", %{})
    assert {:error, _reason} = CompileInputs.from_xref(~s({"lib/a.ex": 1}), %{})
    assert {:error, _reason} = CompileInputs.from_xref(~s([]), %{})
    assert {:error, _reason} = CompileInputs.from_xref(~s({"lib/a.ex": {}, "lib/b.ex": 1}), %{})

    assert {:error, _reason} =
             CompileInputs.from_xref(~s({"lib/a.ex": {"lib/b.ex": "sometimes"}}), %{})
  end

  describe "relative/3" do
    test "a path in the sandbox is named from it, as the project names it" do
      assert CompileInputs.relative("/s/box/INTRO.md", "/s/box", "/p") == "INTRO.md"
      assert CompileInputs.relative("lib/a.ex", "/s/box", "/p") == "lib/a.ex"
    end

    test "a path outside the sandbox is named from the project root" do
      assert CompileInputs.relative("/p/../shared/x.json", "/s/box", "/p") == "../shared/x.json"
      # A sibling whose name starts with the sandbox's is not in it.
      assert CompileInputs.relative("/s/boxer/x.json", "/s/box", "/s/p") == "../boxer/x.json"
    end
  end

  # HOL-610, round 7b: a document added where a test file's documents are, as a
  # `doctest_file` over a wildcard picks it up, changes its inputs. Round 7d: of any
  # extension, as a wildcard may match several (`docs/*.{md,livemd}`).
  test "listed/1 adds the directory of each file a test file read, as a listing" do
    assert CompileInputs.listed(["docs/d.md", "docs/e.md", "INTRO.md"]) ==
             ["docs/d.md", "docs/e.md", "INTRO.md", "docs/*", "./*"]

    # Round 7e: no directory outside the project.
    assert CompileInputs.listed(["../shared/x.json", "../y.json", "/abs/z.json", "..a/b.md"]) ==
             ["../shared/x.json", "../y.json", "/abs/z.json", "..a/b.md", "..a/*"]

    inputs =
      CompileInputs.new(%{}, %{"test/d_test.exs" => CompileInputs.listed(["docs/d.md"])})

    assert CompileInputs.of(inputs, ["test/d_test.exs"]) == {["docs/*", "docs/d.md"], []}
  end
end
