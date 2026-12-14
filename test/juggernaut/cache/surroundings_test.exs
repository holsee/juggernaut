defmodule Juggernaut.Cache.SurroundingsTest do
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Cache.Footprint
  alias Juggernaut.Cache.Surroundings
  alias Juggernaut.Mutator.ModuleScan

  defp around(source), do: Footprint.resolve(Footprint.file(source), "#around")
  defp shop(code), do: "defmodule Shop do\n  def f(x), do: x\n  #{code}\nend\n"

  defp whole?(source) do
    ast = Sourceror.parse_string!(source)
    Surroundings.of(ast, ModuleScan.modules(ast)) == :whole
  end

  test "an edit to what the file compiles into its functions changes the hash" do
    for {from, to} <- [
          {"@limit 5", "@limit 10"},
          {"defmodule State do\n defstruct limit: 5\n end",
           "defmodule State do\n defstruct limit: 10\n end"},
          {"defmodule :state do\n def g, do: 5\n end",
           "defmodule :state do\n def g, do: 10\n end"},
          {"def unquote(name)(), do: 5", "def unquote(name)(), do: 10"},
          {"defmacrop limit, do: 5", "defmacrop limit, do: 10"},
          {"@derive {Inspect, only: [:a]}", "@derive {Inspect, only: [:b]}"},
          {"@behaviour A", "@behaviour B"},
          {"@callback a() :: :ok", "@callback b() :: :ok"},
          {"@macrocallback a() :: :ok", "@macrocallback b() :: :ok"},
          {"@optional_callbacks a: 0", "@optional_callbacks b: 0"}
        ],
        do: refute({from, around(shop(from))} == {from, around(shop(to))})

    # Outside any module read as one.
    for {from, to} <- [{"defstruct limit: 5", "defstruct limit: 10"}, {"def g(x)", "def h(x)"}],
        head <- ["defmodule :state", "defprotocol P"],
        do:
          refute(
            around(shop("") <> "#{head} do\n  #{from}\nend\n") ==
              around(shop("") <> "#{head} do\n  #{to}\nend\n")
          )
  end

  test "an edit in a function body, a comment or a layout changes nothing" do
    source = shop("# Five.\n  @limit 5\n  defmodule Line do\n    def qty(l), do: l.qty\n  end")

    for {from, to} <- [{"do: x", "do: x + 1"}, {"l.qty", "l.count"}, {"# Five.", "# 5.\n\n"}],
        do: assert(around(source) == around(String.replace(source, from, to)))
  end

  describe "a documentation attribute that generates no code" do
    @prose ["@doc", "@moduledoc", "@typedoc", "@spec", "@type", "@typep", "@opaque", "@impl"]

    defp edited?(attribute, code),
      do: around(shop("#{attribute} P1\n#{code}")) != around(shop("#{attribute} P2\n#{code}"))

    test "does not count when nothing in the module can read it" do
      for attribute <- @prose,
          code <- ["", "@limit 5", "def g, do: @limit", "require Logger"],
          do: refute(edited?(attribute, code), attribute)
    end

    test "counts when the module reads it, or has a use or a compile hook" do
      for attribute <- @prose,
          code <- [
            "def help, do: #{attribute}",
            "@help #{attribute}",
            "use GenServer",
            "@before_compile Hooks",
            "@after_compile Hooks",
            "@after_verify Hooks",
            "@on_definition Hooks"
          ],
          do: assert(edited?(attribute, code), attribute <> " " <> code)

      # Reading one does not count another.
      refute edited?("@moduledoc", "def help, do: @doc")
    end
  end

  describe "a file whose functions run while it compiles rests on its whole content" do
    test "one that defines a macro" do
      for code <- ["defmacro m, do: g()", "defmacrop m, do: 1", "defmacro unquote(name)(), do: 1"],
          do: assert(whole?(shop(code)), code)

      assert whole?("defmodule Plain do\n  def f, do: 1\nend\n" <> shop("defmacro m, do: 1"))

      source = shop("defmacro m, do: g()\n  def g, do: 1")
      assert around(source) == "file:" <> Footprint.sha(source)
    end

    test "one where code outside the functions names another module of the file" do
      limits = "defmodule Shop.Limits do\n  def max, do: 5\nend\n"

      for code <- [
            "@limit Shop.Limits.max()",
            "alias Shop.Limits\n  @limit Limits.max()",
            "alias Shop.Limits, as: L\n  @limit L.max()",
            "@limit __MODULE__.Limits.max()",
            "import Shop.Limits",
            "defstruct limits: Shop.Limits"
          ],
          do: assert(whole?(limits <> shop(code)), code)

      assert whole?(shop("defmodule Limits do\n  def max, do: 5\n  end\n  @limit Limits.max()"))
    end

    test "not one that only aliases it, names it in a function, or names its own module" do
      limits = "defmodule Shop.Limits do\n  def max, do: 5\nend\n"

      for code <- [
            "alias Shop.Limits",
            "alias Shop.Limits, as: L\n  def g, do: L.max()",
            "require Shop.Limits",
            "@limit Other.max()",
            "alias Other.Thing\n  @limit Thing.max()",
            "@me Shop"
          ],
          do: refute(whole?(limits <> shop(code)), code)
    end
  end

  test "a file that does not parse, or has no module, rests on its content or its code" do
    broken = "defmodule Broken do def f(, do: 1 end"
    assert around(broken) == "file:" <> Footprint.sha(broken)
    refute around("IO.puts(1)\n") == around("IO.puts(2)\n")
  end
end
