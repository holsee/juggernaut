defmodule Juggernaut.Cache.SurroundingsTest do
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Cache.Footprint

  defp around(source), do: Footprint.resolve(Footprint.file(source), "#around")
  defp shop(code), do: "defmodule Shop do\n  def f(x), do: x\n  #{code}\nend\n"

  # Whether the hash sees an edit in the body of a function, so in all the code.
  defp whole?(source) do
    source =~ "def f(x), do: x\n" or flunk("no f/1 in #{source}")
    around(source) != around(String.replace(source, "def f(x), do: x\n", "def f(x), do: x + 1\n"))
  end

  describe "a file of one module and no macro" do
    test "rests on what is compiled into its functions" do
      for {from, to} <- [
            {"@limit 5", "@limit 10"},
            {"defstruct limit: 5", "defstruct limit: 10"},
            {"def unquote(name)(), do: 5", "def unquote(name)(), do: 10"},
            {"for n <- [5], do: def(unquote(:g)(), do: unquote(n))",
             "for n <- [10], do: def(unquote(:g)(), do: unquote(n))"},
            {"@derive {Inspect, only: [:a]}", "@derive {Inspect, only: [:b]}"},
            {"@behaviour A", "@behaviour B"},
            {"@callback a() :: :ok", "@callback b() :: :ok"},
            {"@macrocallback a() :: :ok", "@macrocallback b() :: :ok"},
            {"@optional_callbacks a: 0", "@optional_callbacks b: 0"}
          ] do
        refute {from, around(shop(from))} == {from, around(shop(to))}
        refute {from, whole?(shop(from))} == {from, true}
      end

      refute around("l = 5\n" <> shop("@limit l")) == around("l = 10\n" <> shop("@limit l"))
      refute around("IO.puts(1)\n") == around("IO.puts(2)\n")
    end

    test "does not rest on a function body, a comment or the layout" do
      source = shop("# Five.\n  @limit 5")
      refute whole?(source)
      assert around(source) == around(String.replace(source, "# Five.", "# 5.\n\n"))

      refute whole?("defimpl Size, for: Shop do\n  def f(x), do: x\nend\n")

      for code <- [
            "use GenServer",
            "@compile {:no_warn_undefined, B}",
            "def g, do: Module.concat(A, B)"
          ],
          do: refute(whole?(shop(code)), code)

      for outside <- ["alias B\n", "import B\n", "require B\n", "alias B, as: C\n"],
          do: refute(whole?(outside <> shop("")), outside)
    end

    # HOL-610, round 2: the names of its functions are read at run time
    # (`function_exported?/3`, `__info__/1`, a LiveView's `handle_params/3`), and the order
    # of its code decides what an attribute or a decorator applies to.
    test "rests on the names of its functions and the order of its code" do
      for {from, to} <- [
            {"", "def g, do: 1"},
            {"", "defp g, do: 1"},
            {"def g, do: 1", "def g(a), do: a"},
            {"def g, do: 1", "defp g, do: 1"},
            {"@limit 10\n  def small(n), do: n < @limit\n  @limit 100",
             "@limit 10\n  @limit 100\n  def small(n), do: n < @limit"},
            {"def code(_), do: 0\n  for k <- [:a], do: def(code(unquote(k)), do: 1)",
             "for k <- [:a], do: def(code(unquote(k)), do: 1)\n  def code(_), do: 0"},
            {"@decorate :auth\n  def show(x), do: x\n  def delete(x), do: x",
             "def show(x), do: x\n  @decorate :auth\n  def delete(x), do: x"},
            {"@x 1\n  def k(:a), do: @x\n  @x 2\n  def k(:b), do: @x",
             "@x 1\n  def k(:a), do: @x\n  def k(:b), do: @x\n  @x 2"},
            {"def k(:a), do: 1\n  def k(:b), do: 2\n  def m, do: 3",
             "def k(:a), do: 1\n  def m, do: 3\n  def k(:b), do: 2"},
            {"def k(:a), do: 1\n  @decorate :auth\n  def k(:b), do: 2",
             "@decorate :auth\n  def k(:a), do: 1\n  def k(:b), do: 2"},
            {"def k(:a), do: @x\n  @x 2\n  def k(:b), do: @x",
             "def k(:a), do: @x\n  def k(:b), do: @x"},
            {"def k(:a), do: 1\n  def m, do: 3\n  def k(:b), do: 2",
             "def k(:a), do: 1\n  def k(:b), do: 2\n  def m, do: 3"},
            {"@tag 1", "@tag 1\n  @tag 1"}
          ],
          do: refute({to, around(shop(from))} == {to, around(shop(to))})
    end

    # HOL-610, round 4: a function whose clauses stand in more than one run (an attribute,
    # a `for`, a directive or a decorator between them): a clause moved from one run to
    # another changes neither the runs nor the function's hash, yet what applies to it does.
    test "rests on which run of its function a clause stands in" do
      for {from, to} <- [
            {"@x 1\n  def k(:a), do: @x\n  def k(:b), do: @x\n  @x 2\n  def k(:c), do: @x",
             "@x 1\n  def k(:a), do: @x\n  @x 2\n  def k(:b), do: @x\n  def k(:c), do: @x"},
            {"def m(1), do: 1\n  def m(2), do: 2\n  for n <- [3], do: def(m(unquote(n)), do: 3)\n  def m(_), do: 0",
             "def m(1), do: 1\n  for n <- [3], do: def(m(unquote(n)), do: 3)\n  def m(2), do: 2\n  def m(_), do: 0"},
            {"def k(:a), do: 1\n  def k(:b), do: B.x()\n  alias Other, as: B\n  def k(:c), do: B.x()",
             "def k(:a), do: 1\n  alias Other, as: B\n  def k(:b), do: B.x()\n  def k(:c), do: B.x()"},
            {"def k(:a), do: 1\n  def k(:b), do: 2\n  @decorate :auth\n  def k(:c), do: 3",
             "def k(:a), do: 1\n  @decorate :auth\n  def k(:b), do: 2\n  def k(:c), do: 3"},
            {"def k(:a), do: 1\n  def k(:b), do: 2\n  require Logger\n  def k(:c), do: 3",
             "def k(:a), do: 1\n  require Logger\n  def k(:b), do: 2\n  def k(:c), do: 3"}
          ],
          do: refute({to, around(shop(from))} == {to, around(shop(to))})

      # One run: a clause reordered keeps the outline (the function's hash changes).
      assert around(shop("def g(:a), do: 1\n  def g(:b), do: 2")) ==
               around(shop("def g(:b), do: 2\n  def g(:a), do: 1"))
    end

    # HOL-610, round 3: a clause added to or removed from a function changes that
    # function's hash only; through the boot record it would drop every result.
    test "does not rest on how many clauses a function has" do
      for {from, to} <- [
            {"def g(:a), do: 1\n  def h(x), do: x",
             "def g(:a), do: 1\n  def g(:b), do: 2\n  def h(x), do: x"},
            {"def g(:a), do: 1\n  def g(:b), do: 2\n  def g(:c), do: 3",
             "def g(:a), do: 1\n  def g(:c), do: 3"},
            {"@impl true\n  def handle_info(:tick, n), do: n + 1",
             "@impl true\n  def handle_info(:tick, n), do: n + 1\n  def handle_info(:reset, _n), do: 0"},
            {"def k(a, b \\\\ 1)\n  def k(a, 1), do: a\n  def k(a, b), do: a + b",
             "def k(a, b \\\\ 1)\n  def k(a, 2), do: a\n  def k(a, 1), do: a\n  def k(a, b), do: a + b"}
          ],
          do: assert({to, around(shop(from))} == {to, around(shop(to))})
    end

    # HOL-610, round 2: a function of the module that runs while it compiles or loads.
    test "is whole when a function of it can run as it compiles or loads" do
      for code <- [
            "@compile {:inline, g: 1}",
            "@compile inline: [g: 1]",
            "@compile [:debug_info, inline: [g: 1]]",
            "if true, do: @compile({:inline, g: 1})",
            "@on_load :f",
            "@before_compile Hooks",
            "@after_compile __MODULE__",
            "@after_verify __MODULE__",
            "@on_definition Hooks",
            "@spec_of Module.get_definition(__MODULE__, {:f, 1})",
            "@names Module.definitions_in(__MODULE__)",
            "@f? Module.defines?(__MODULE__, {:f, 1})",
            "def g, do: unquote(Module.definitions_in(__MODULE__, :def))",
            # HOL-610, round 3: a hook or an inline in a form that is not a literal.
            "Module.put_attribute(__MODULE__, :compile, {:inline, g: 1})",
            "Module.put_attribute(__MODULE__, :on_load, :f)",
            "Module.put_attribute(__MODULE__, :before_compile, Hooks)",
            "Module.put_attribute(__MODULE__, name, :f)",
            "@inlined {:inline, g: 1}\n  @compile @inlined",
            "@compile unquote(opts)",
            "for c <- [{:inline, g: 1}], do: @compile(c)",
            # HOL-610, round 4: a value a call works out, and a piped put_attribute.
            "@compile Opts.fast()",
            "import Opts\n  @compile fast()",
            "__MODULE__ |> Module.put_attribute(:on_load, :f)",
            "__MODULE__ |> Module.put_attribute(:compile, {:inline, g: 1})"
          ],
          do: assert({code, whole?(shop(code))} == {code, true})

      for code <- [
            "@compile {:no_warn_undefined, B}",
            "@compile :debug_info",
            "@compile {:no_warn_undefined, __MODULE__.Helper}",
            "@compile {:no_warn_undefined, Opts}",
            "@compile {:no_warn_undefined, [{Opts, :fast, 0}]}",
            "Module.put_attribute(__MODULE__, Boundary, [])",
            "@compile [:debug_info, {:no_warn_undefined, [B, C]}]",
            "Module.put_attribute(__MODULE__, :limit, 5)",
            # HOL-610, round 5: piped, the value is no name.
            "__MODULE__ |> Module.put_attribute(:limit, value)"
          ],
          do: refute({code, whole?(shop(code))} == {code, true})

      for {before, later} <- [{"IO.puts(1)\n", ""}, {"", "Shop.f(1)\n"}, {"l = 5\n", ""}],
          do:
            assert({before, later, whole?(before <> shop("") <> later)} == {before, later, true})
    end

    test "that does not parse rests on its content" do
      broken = "defmodule Broken do def f(, do: 1 end"
      assert around(broken) == "file:" <> Footprint.sha(broken)
    end
  end

  describe "a documentation attribute that generates no code" do
    @prose ["@doc", "@moduledoc", "@typedoc", "@spec", "@type", "@typep", "@opaque", "@impl"]

    defp edited?(attribute, code),
      do: around(shop("#{attribute} P1\n#{code}")) != around(shop("#{attribute} P2\n#{code}"))

    test "does not count when nothing in the module can read it" do
      for attribute <- @prose,
          code <- [
            "",
            "@limit 5",
            "def g, do: @limit",
            "require Logger",
            "def use, do: use",
            "def g(a), do: {Module.concat(a, B), Module.safe_concat(a, B), Module.split(a)}",
            "def g(a), do: a.get_attribute(:doc)",
            "alias Shop.Module"
          ],
          do: refute(edited?(attribute, code), attribute <> " " <> code)
    end

    test "counts when the module can read it" do
      for attribute <- @prose,
          code <- [
            "def help, do: #{attribute}",
            "def help, do: #{attribute}()",
            "@help #{attribute}",
            "use GenServer",
            "if Code.ensure_loaded?(B), do: use(B)",
            "@before_compile Hooks",
            "@after_compile Hooks",
            "@after_verify Hooks",
            "@on_definition Hooks",
            "@on_load :f",
            "if true, do: @before_compile Hooks",
            "@help Module.get_attribute(__MODULE__, :doc)",
            "def help, do: unquote(Module.get_last_attribute(__MODULE__, :doc))",
            "@spec_of Module.get_definition(__MODULE__, {:f, 1})",
            "@help Enum.map([:doc], &Module.get_attribute(__MODULE__, &1))",
            "@help Elixir.Module.get_attribute(__MODULE__, :doc)",
            "@help :\"Elixir.Module\".get_attribute(__MODULE__, :doc)",
            "alias Module, as: M\n  @help M.get_attribute(__MODULE__, :doc)",
            "import Module\n  @help get_attribute(__MODULE__, :doc)"
          ],
          do: assert(edited?(attribute, code), attribute <> " " <> code)

      # Reading one does not count another, but an attribute whose value reads it does.
      refute edited?("@moduledoc", "def help, do: @doc")
      assert edited?("@moduledoc", "@doc @moduledoc\n  def help, do: @doc")
    end
  end

  # HOL-610: the functions of one module can run while another of the file compiles.
  describe "a file of several modules, or with a macro, rests on all its code" do
    test "in whatever form they are defined" do
      for code <- [
            "defmodule Line do\n  end",
            "defmodule :line do\n  end",
            "defmodule unquote(name) do\n  end",
            "defimpl Size, for: [A, B] do\n  end",
            "defprotocol Size do\n  end",
            "Kernel.defmodule Line do\n  end",
            "for n <- [A], do: defmodule(n, do: nil)",
            "if true, do: defmodule(Line, do: nil)",
            "def g, do: quote(do: defmodule(Line, do: nil))",
            "Module.create(Line, nil, __ENV__)",
            "Elixir.Module.create(Line, nil, __ENV__)",
            ":\"Elixir.Module\".create(Line, nil, __ENV__)",
            "alias Module, as: M\n  M.create(Line, nil, __ENV__)",
            "import Module\n  create(Line, nil, __ENV__)",
            "require Module, as: M\n  M.create(Line, nil, __ENV__)",
            "defmacro m, do: f(1)",
            "defmacrop m, do: 1",
            "defmacro unquote(name)(), do: 1",
            "Kernel.defmacro(m, do: 1)"
          ] do
        assert {code, whole?(shop(code))} == {code, true}
        assert {code, whole?(code <> "\n" <> shop(""))} == {code, true}
      end

      # Nothing is read as a module: the file's only one is made in other code.
      assert whole?("for n <- [A] do\n  defmodule n do\n  def f(x), do: x\n  end\nend\n")
      assert whole?("defprotocol P do\n  def f(x), do: x\nend\n")
    end

    test "but not on its comments or its layout" do
      source = shop("# Five.\n  defmodule Line do\n    def qty(l), do: l.qty\n  end")

      for {from, to} <- [
            {"# Five.", "# 5.\n\n"},
            {"l.qty\n", "l.qty\n    # Last in the body.\n"},
            {"end\nend\n", "end\nend\n# Last in the file.\n"}
          ],
          do: assert({to, around(source)} == {to, around(String.replace(source, from, to))})
    end

    test "nor is a file whole for a name that only looks alike" do
      for code <- [
            "def g(a), do: Repo.create(a, 1, 2)",
            "alias Shop.Module\n  def g(a), do: Module.Other.create(a)",
            "def defmodule, do: defmodule",
            "@limit Other.max()",
            "def g, do: Shop.Limits.max()"
          ],
          do: refute(whole?(shop(code)), code)
    end

    # Each was a cached kill that stood after the edit (the review of HOL-610).
    @limits "defmodule A.Limits do\n  def max, do: 5\n  def all, do: [5, 7]\n" <>
              "  def __on_definition__(_e, _k, _n, _a, _g, _b), do: :ok\nend\n"

    for {name, code} <- [
          module_body: "defmodule A do\n  @l A.Limits.max()\nend",
          body: "defmodule A do\n  def big?(n), do: n > unquote(A.Limits.max())\nend",
          guard: "defmodule A do\n  def big?(n) when n in unquote(A.Limits.all()), do: 1\nend",
          default:
            "defmodule A do\n  def big?(n, l \\\\ unquote(A.Limits.max())), do: n > l\nend",
          alias: "defmodule A do\n  alias A.Limits\n  def l, do: unquote(Limits.max())\nend",
          import: "defmodule A do\n  import A.Limits\n  def l, do: unquote(max())\nend",
          require_as: "defmodule A do\n  require A.Limits, as: L\n  @l L.max()\nend",
          alias_outside: "alias A.Limits, as: L\ndefmodule A do\n  @l L.max()\nend",
          alias_elixir: "defmodule A do\n  alias Elixir, as: E\n  @l E.A.Limits.max()\nend",
          atom: "defmodule A do\n  @l :\"Elixir.A.Limits\".max()\nend",
          concat: "defmodule A do\n  @l Module.concat(__MODULE__, \"Limits\").max()\nend",
          moduledoc: "defmodule A do\n  @moduledoc A.Limits.max()\n  def l, do: @moduledoc\nend",
          interpolated:
            "defmodule A do\n  @moduledoc \"\#{A.Limits.max()}\"\n  def l, do: @moduledoc\nend",
          binding: "l = A.Limits.max()\ndefmodule A do\n  @l l\nend",
          generated: "for l <- [A.Limits.max()] do\n  defmodule A do\n    @l l\n  end\nend",
          created: "Module.create(A, quote(do: @l A.Limits.max()), Macro.Env.location(__ENV__))",
          atom_module: "defmodule :limits do\n  defmacro l, do: A.Limits.max()\nend",
          struct: "defmodule A do\n  require A.Limits, as: L\n  defstruct l: L.max()\nend",
          derive:
            "defmodule A do\n  @derive {Inspect, only: A.Limits.all()}\n  defstruct a: 1\nend",
          impl:
            "defimpl P, for: [Integer, Atom] do\n  @l A.Limits.max()\n  def l(_), do: @l\nend",
          on_definition: "defmodule A do\n  @on_definition A.Limits\nend"
        ] do
      test "an edit to a function another module runs is seen: #{name}" do
        # The function each case runs as it compiles.
        {from, to} =
          case unquote(name) do
            name when name in [:guard, :derive] -> {"[5, 7]", "[5, 8]"}
            :on_definition -> {"_b), do: :ok", "_b), do: :seen"}
            _max -> {"max, do: 5", "max, do: 10"}
          end

        source = @limits <> unquote(code) <> "\n"
        assert String.contains?(source, from)
        refute around(source) == around(String.replace(source, from, to))
      end
    end

    test "an edit to a module nested in another is seen" do
      for code <- [
            "def big?(n), do: n > unquote(Limits.max())",
            "def b(n, l \\\\ unquote(Limits.max()))"
          ] do
        source = shop("defmodule Limits do\n  def max, do: 5\n  end\n" <> code)
        refute around(source) == around(String.replace(source, "do: 5", "do: 10"))
      end
    end
  end

  test "an alias of Elixir itself does not stop the hashing" do
    assert <<_::binary-size(64)>> = around(shop("alias Elixir, as: E\n  @l E.Kernel.abs(5)"))
  end
end
