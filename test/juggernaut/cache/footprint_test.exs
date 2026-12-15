defmodule Juggernaut.Cache.FootprintTest do
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Cache.Footprint
  alias Juggernaut.Cache.LoadProof

  # The modules these files call outside them (`Setup`, `Shop.Limits`) stand for the
  # project's: known, as the sandbox would build them (`Juggernaut.Cache.known/1`).
  defp loads(source), do: Footprint.loads(source, fn _module -> true end)
  defp load_names(source), do: Footprint.load_names(source, fn _module -> true end)

  @source """
  defmodule Shop.Cart do
    @limit 10
    alias Shop.Item

    # The total of the items.
    def total(items), do: Enum.sum(Enum.map(items, &Item.price/1))

    def full?(items) when length(items) >= @limit, do: true
    def full?(_items), do: false

    defmodule Line do
      def qty(%{qty: qty}), do: qty
    end
  end
  """

  defp hashes(source), do: Footprint.file(source)
  defp fun(hashes, key), do: Footprint.resolve(hashes, key)

  test "keys name the module, the function and its arity" do
    assert Footprint.key(Shop.Cart, :total, 1) == "Elixir.Shop.Cart|total/1"
  end

  test "every function of every module, nested ones included, has a hash" do
    hashes = hashes(@source)

    assert Map.keys(hashes.functions) |> Enum.sort() == [
             "Elixir.Shop.Cart.Line|qty/1",
             "Elixir.Shop.Cart|full?/1",
             "Elixir.Shop.Cart|total/1"
           ]

    assert Map.keys(hashes.modules) |> Enum.sort() == [
             "Elixir.Shop.Cart",
             "Elixir.Shop.Cart.Line"
           ]
  end

  test "comments, blank lines and layout do not change a hash" do
    edited =
      @source
      |> String.replace("# The total of the items.", "# Sums the prices.\n")
      |> String.replace("def full?(_items), do: false", "def full?(_items) do\n    false\n  end")

    before = hashes(@source)
    later = hashes(edited)

    for key <- Map.keys(before.functions), do: assert(fun(before, key) == fun(later, key))
  end

  test "an edit in one function changes its hash only" do
    edited = String.replace(@source, "do: false", "do: nil")
    before = hashes(@source)
    later = hashes(edited)

    refute fun(before, "Elixir.Shop.Cart|full?/1") == fun(later, "Elixir.Shop.Cart|full?/1")
    assert fun(before, "Elixir.Shop.Cart|total/1") == fun(later, "Elixir.Shop.Cart|total/1")
    assert fun(before, "Elixir.Shop.Cart.Line|qty/1") == fun(later, "Elixir.Shop.Cart.Line|qty/1")
  end

  test "a change to the module's context (an attribute, an alias) changes all its functions" do
    for edited <- [
          String.replace(@source, "@limit 10", "@limit 11"),
          String.replace(@source, "alias Shop.Item", "alias Shop.Other, as: Item")
        ] do
      before = hashes(@source)
      later = hashes(edited)

      refute fun(before, "Elixir.Shop.Cart|total/1") == fun(later, "Elixir.Shop.Cart|total/1")
      refute fun(before, "Elixir.Shop.Cart|full?/1") == fun(later, "Elixir.Shop.Cart|full?/1")
      # The nested module has a context of its own.
      assert fun(before, "Elixir.Shop.Cart.Line|qty/1") ==
               fun(later, "Elixir.Shop.Cart.Line|qty/1")
    end
  end

  # HOL-610: a recorded footprint stood after such an edit, so a cached kill did too.
  test "an edit to code read as no clause and no module changes the functions around it" do
    for {from, to} <- [
          {"def unquote(name)(x), do: x + 1", "def unquote(name)(x), do: x + 2"},
          {"defp unquote(name)(x) when x > 1, do: x", "defp unquote(name)(x) when x > 2, do: x"},
          {"def unquote(head), do: 1", "def unquote(head), do: 2"},
          {"def made(unquote_splicing(args)), do: 1", "def made(unquote_splicing(args)), do: 2"},
          {"defmacro unquote(name)(), do: 1", "defmacro unquote(name)(), do: 2"},
          {"defmodule :my_mod do\n def g, do: 1\n end",
           "defmodule :my_mod do\n def g, do: 2\n end"},
          {"defmodule unquote(name) do\n def g, do: 1\n end",
           "defmodule unquote(name) do\n def g, do: 2\n end"},
          {"defmodule __MODULE__.Foo do\n def g, do: 1\n end",
           "defmodule __MODULE__.Foo do\n def g, do: 2\n end"},
          {"defimpl P, for: [A, B] do\n def g(_), do: 1\n end",
           "defimpl P, for: [A, B] do\n def g(_), do: 2\n end"},
          {"defimpl P, for: __MODULE__.Foo do\n def g(_), do: 1\n end",
           "defimpl P, for: __MODULE__.Foo do\n def g(_), do: 2\n end"}
        ] do
      [before, later] =
        for code <- [from, to],
            do: hashes("defmodule Shop do\n  def f(x), do: x\n  #{code}\nend\n")

      # A function the source names, and one only the computed name gives.
      for key <- ["Elixir.Shop|f/1", "Elixir.Shop|made/0", "#exports"],
          do: refute({from, fun(before, key)} == {from, fun(later, key)})
    end
  end

  test "a function not written in the source resolves to its module's context" do
    hashes = hashes(@source)

    assert fun(hashes, "Elixir.Shop.Cart|__struct__/0") == hashes.modules["Elixir.Shop.Cart"]
    assert fun(hashes, "Elixir.Elsewhere|f/0") == "file:" <> hashes.sha
  end

  # HOL-610, round 2: their code is in the clauses that hold it.
  test "an anonymous function or a comprehension resolves to the function that holds it" do
    source = """
    defmodule A do
      def run(l), do: Enum.map(l, fn n -> n > 5 end)
      def a <~> b, do: Enum.map(a, &(&1 + b))
      def other, do: 1
    end
    """

    edited = String.replace(source, "n > 5", "n > 10")

    for {key, of} <- [
          {"Elixir.A|-run/1-fun-0-/1", "Elixir.A|run/1"},
          {"Elixir.A|-run/1-lc$^0/1-0-/2", "Elixir.A|run/1"},
          {"Elixir.A|-<~>/2-fun-0-/1", "Elixir.A|<~>/2"}
        ] do
      assert {key, fun(hashes(source), key)} == {key, fun(hashes(source), of)}
    end

    refute fun(hashes(source), "Elixir.A|-run/1-fun-0-/1") ==
             fun(hashes(edited), "Elixir.A|-run/1-fun-0-/1")

    # One the module does not write falls back as any other key does.
    assert fun(hashes(source), "Elixir.A|-gone/0-fun-0-/1") == hashes(source).modules["Elixir.A"]
  end

  # HOL-610, round 3: `defoverridable` renames the clauses it was given, and the compiler
  # names their closures after the new name.
  test "a function renamed by defoverridable, or a closure of it, resolves to its clauses" do
    source = """
    defmodule A do
      def make, do: fn n -> n > 5 end
      defoverridable make: 0
      def make, do: super()
    end
    """

    for key <- ["Elixir.A|-make (overridable 1)/0-fun-0-/1", "Elixir.A|make (overridable 1)/0"] do
      assert {key, fun(hashes(source), key)} == {key, fun(hashes(source), "Elixir.A|make/0")}
      refute {key, fun(hashes(source), key)} == {key, hashes(source).modules["Elixir.A"]}
    end
  end

  test "an arity a default argument makes resolves to the clauses that declare it" do
    source = """
    defmodule A do
      def big?(n, max \\\\ limit(:low)), do: n > max
      def limit(:low), do: 5
      def two(a \\\\ 1, b \\\\ 2), do: a + b
      def two(a), do: a
    end
    """

    hashes = hashes(source)
    assert fun(hashes, "Elixir.A|big?/1") == fun(hashes, "Elixir.A|big?/2")
    assert fun(hashes, "Elixir.A|two/0") == fun(hashes, "Elixir.A|two/2")
    # An arity the module also writes keeps its own clauses.
    refute fun(hashes, "Elixir.A|two/1") == fun(hashes, "Elixir.A|two/2")

    edited = hashes(String.replace(source, "limit(:low)", "limit(:high)"))
    refute fun(hashes, "Elixir.A|big?/1") == fun(edited, "Elixir.A|big?/1")
  end

  test "a source that does not parse resolves everything to its content" do
    hashes = hashes("defmodule Broken do def f(, do: 1 end")
    assert hashes.functions == %{}
    assert fun(hashes, "Elixir.Broken|f/0") == "file:" <> hashes.sha
  end

  # HOL-610: a new function is seen by the code around the file's functions, not by them.
  test "adding a function keeps every function's hash, and changes the code around them" do
    source = "defmodule A do\n  def big?(n), do: n > 5\n\n  def small?(n), do: n < 2\nend\n"

    added =
      String.replace(source, "\n  def small?", "\n  def mid?(n), do: n == 3\n\n  def small?")

    assert Map.drop(hashes(added).functions, ["Elixir.A|mid?/1"]) == hashes(source).functions
    refute hashes(added).around == hashes(source).around
  end

  test "a file's exports hash its modules' contexts and its functions' names, not their bodies" do
    exports = fun(hashes(@source), "#exports")
    assert "exports:" <> _hash = exports

    # A function body changes: the exports stand.
    assert fun(hashes(String.replace(@source, "do: false", "do: nil")), "#exports") == exports

    for edited <- [
          # A module's context (where a struct and the attributes are).
          String.replace(@source, "@limit 10", "@limit 11"),
          String.replace(
            @source,
            "defmodule Line do\n",
            "defmodule Line do\n    defstruct [:qty]\n"
          ),
          # A function added, removed or renamed.
          String.replace(
            @source,
            "def full?(_items), do: false",
            "def full?(_items), do: false\n  def empty?(items), do: items == []"
          ),
          String.replace(@source, "def total(items)", "def sum(items)")
        ] do
      refute fun(hashes(edited), "#exports") == exports
    end

    # A file with no module rests on its content.
    script = hashes("IO.puts(:hi)\n")
    assert fun(script, "#exports") == "file:" <> script.sha

    # The names are sorted, so the hash does not hang on a map's order: more functions
    # than a small map holds, which keeps its keys in order.
    many =
      hashes(
        "defmodule Many do\n" <> Enum.map_join(1..40, &"  def f#{&1}, do: #{&1}\n") <> "end\n"
      )

    names = many.functions |> Map.keys() |> Enum.sort()
    digest = :erlang.term_to_binary({many.modules, names}, [:deterministic])
    assert fun(many, "#exports") == "exports:" <> Footprint.sha(digest)
  end

  # HOL-610, round 3: `@on_load` runs as the module loads, before any counting.
  test "on_load?/1 finds a function to run as the module loads, in any form it is set" do
    for code <- [
          "@on_load :load",
          "Module.put_attribute(__MODULE__, :on_load, :load)",
          "Module.put_attribute(__MODULE__, name, :load)",
          "__MODULE__ |> Module.put_attribute(:on_load, :load)"
        ],
        do: assert({code, Footprint.on_load?("defmodule A do\n  #{code}\nend\n")} == {code, true})

    for code <- [
          "@limit :on_load",
          "Module.put_attribute(__MODULE__, :limit, :on_load)",
          "Module.put_attribute(__MODULE__, Boundary, [])",
          ""
        ],
        do: refute({code, Footprint.on_load?("defmodule A do\n  #{code}\nend\n")} == {code, true})

    refute Footprint.on_load?("defmodule A do def f(, do: 1 end on_load")
  end

  # HOL-610, round 3: what a test file runs as it loads, outside its tests.
  test "loads/1 digests what a test file runs as it loads, and nothing for tests alone" do
    test_file = fn code ->
      """
      defmodule ShopTest do
        use ExUnit.Case, async: true
        import Shop
        alias Shop.Cart
        require Logger
        doctest Shop
        @moduletag :slow
        @tag timeout: 1_000
        #{code}

        setup do
          {:ok, cart: Cart.new()}
        end

        setup_all :start

        describe "total/1" do
          @describetag :total
          test "sums", %{cart: cart}, do: assert(total(cart) == 0)
        end

        test "pending"

        defp start(_context), do: :ok
      end
      """
    end

    assert loads(test_file.("")) == nil

    # Attributes of constants, in any form, and tests a comprehension generates run nothing.
    for code <- [
          "@known %{\"a\" => {:killed, 1}, b: [1, 2]}",
          "@files ~w(lib/a.ex lib/b.ex)",
          "@seeds 1..40",
          "@mutant %Shop.Mutant{id: \"a\", line: -1}",
          "@both [@known, @files]",
          "@source ~S\"\"\"\n  defmodule A do\n  end\n  \"\"\"",
          "for n <- 1..3 do\n    test \"report \#{n}\", do: assert(n > 0)\n  end",
          "for n <- 1..3 do\n    @tag n: n\n    test \"report \#{n}\", do: assert(n > 0)\n  end"
        ],
        do: assert({code, loads(test_file.(code))} == {code, nil})

    assert is_binary(loads(test_file.("for n <- Setup.cases(), do: test(\"x\")")))

    assert is_binary(loads(test_file.("for n <- 1..3 do\n    Setup.wide!(n)\n  end")))
    assert loads(String.replace(test_file.(""), "== 0", "== 1")) == nil

    for code <- [
          "Setup.wide!()",
          "@data Shop.load()",
          "describe \"x\" do\n    Setup.wide!()\n  end",
          "Mox.defmock(Shop.Mock, for: Shop.Behaviour)"
        ] do
      digest = loads(test_file.(code))
      assert {code, is_binary(digest)} == {code, true}
      refute {code, digest} == {code, loads(test_file.(code <> "\n  Setup.more!()"))}
      # Its tests are not part of it.
      assert digest == loads(String.replace(test_file.(code), "== 0", "== 1"))
    end

    assert is_binary(loads("Code.require_file(\"helper.exs\", __DIR__)\n"))
    assert loads("defmodule Broken do def f(, do: 1 end") != nil
  end

  # HOL-610, round 4: the edges of what counts as constant (S8), and a constant attribute
  # that code run as the file loads reads (S4).
  test "loads/1 leaves out constants in any stdlib form, and keeps what load code reads" do
    file = fn code ->
      "defmodule ShopTest do\n  use ExUnit.Case\n  #{code}\n\n  test \"t\", do: assert(1 == 1)\nend\n"
    end

    for code <- [
          "@m %{}",
          "describe \"x\" do\n    @m %{}\n    test \"y\", do: :ok\n  end",
          "@s %Shop.S{a: 1, b: [:x]}",
          "@b <<1, 2>>",
          "@n -1",
          "@r 1..10//2",
          "@tag timeout: -1",
          "@r ~r/a+/i",
          "@s ~s(a)",
          "@s ~S(a)",
          "@c ~c(a)",
          "@w ~w(a b)a",
          "@w ~W(a b)",
          "@d ~D[2026-01-01]",
          "@t ~T[10:00:00]",
          "@n ~N[2026-01-01 10:00:00]",
          "@u ~U[2026-01-01 10:00:00Z]",
          "Enum.each([1, 2], fn n ->\n    test \"n \#{n}\", do: assert(n > 0)\n  end)"
        ],
        do: assert({code, loads(file.(code))} == {code, nil})

    # Tests a comprehension generates: an edit to their bodies keeps the digest (none).
    generated = "for n <- 1..3 do\n    test \"n \#{n}\", do: assert(n > 0)\n  end"
    assert loads(file.(String.replace(generated, "n > 0", "n > -1"))) == nil

    for code <- [
          "@x ~X(abc)",
          "@w ~w(a \#{Setup.x()})",
          "@s \"a\#{Setup.x()}\"",
          "@m %{at: DateTime.utc_now()}",
          "@base %{a: 0}\n  @m %{@base | a: 1}",
          "@data Setup.load()",
          "Setup.wide!()",
          "feature \"x\" do\n    :ok\n  end",
          "Enum.each(Setup.cases(), fn n ->\n    test \"n \#{n}\", do: assert(n > 0)\n  end)"
        ],
        do: assert({code, is_binary(loads(file.(code)))} == {code, true})

    # The generators or the filters of a comprehension changing.
    for {from, to} <- [
          {"for n <- Setup.cases(), do: test(\"n\")", "for n <- Setup.other(), do: test(\"n\")"},
          {"for n <- Setup.cases(), n > 1, do: test(\"n\")",
           "for n <- Setup.cases(), n > 2, do: test(\"n\")"}
        ],
        do: refute({to, loads(file.(from))} == {to, loads(file.(to))})

    # A constant attribute that load code reads is part of it.
    reads = "@limit 5\n  Application.put_env(:shop, :limit, @limit)"

    refute loads(file.(reads)) ==
             loads(file.(String.replace(reads, "5", "10")))

    attrs = "@attrs %{name: \"a\"}\n  @base @attrs\n  Setup.insert!(@base)"

    refute loads(file.(attrs)) ==
             loads(file.(String.replace(attrs, "\"a\"", "\"b\"")))

    # One no load code reads is not.
    unread = "@create_attrs %{name: \"a\"}\n  Setup.wide!()"

    assert loads(file.(unread)) ==
             loads(file.(String.replace(unread, "\"a\"", "\"b\"")))
  end

  describe "record/2 and stands?/2" do
    # One module: with the nested one, an edit to any function would bring the file down.
    @cart String.replace(
            @source,
            ~r/\n  defmodule Line do.*?\n  end\n/s,
            "\n  def size(items), do: length(items)\n"
          )

    setup do
      root = Juggernaut.TestPaths.unique_tmp("jg-footprint")
      File.mkdir_p!(Path.join(root, "lib"))
      File.write!(Path.join(root, "lib/cart.ex"), @cart)
      on_exit(fn -> File.rm_rf!(root) end)
      %{root: root}
    end

    defp current(root, recorded), do: Footprint.current(root, [recorded])

    test "a recorded footprint stands while its functions are unchanged", %{root: root} do
      recorded =
        Footprint.record(root, [
          {"lib/cart.ex", Shop.Cart, :total, 1},
          {"lib/cart.ex", Shop.Cart, :full?, 1}
        ])

      assert %{"lib/cart.ex" => %{"sha" => _sha, "functions" => functions}} = recorded

      assert functions |> Map.keys() |> Enum.sort() ==
               ["#around", "Elixir.Shop.Cart|full?/1", "Elixir.Shop.Cart|total/1"]

      assert Footprint.stands?(recorded, current(root, recorded))

      # Another function of the file changes: the footprint still stands.
      File.write!(
        Path.join(root, "lib/cart.ex"),
        String.replace(@cart, "do: length(items)", "do: Enum.count(items)")
      )

      assert Footprint.stands?(recorded, current(root, recorded))

      # One of its functions changes: it falls.
      File.write!(Path.join(root, "lib/cart.ex"), String.replace(@cart, "do: false", "do: nil"))
      refute Footprint.stands?(recorded, current(root, recorded))
    end

    test "a recorded footprint falls when a function with a computed name changes",
         %{root: root} do
      source = "defmodule Shop.Cart do\n  def unquote(name)(x), do: x + 1\nend\n"
      File.write!(Path.join(root, "lib/cart.ex"), source)
      recorded = Footprint.record(root, [{"lib/cart.ex", Shop.Cart, :made, 1}])
      assert Footprint.stands?(recorded, current(root, recorded))

      File.write!(Path.join(root, "lib/cart.ex"), String.replace(source, "+ 1", "+ 2"))
      refute Footprint.stands?(recorded, current(root, recorded))
    end

    test "recorded/4 rests a file on its whole content, or on its exports", %{root: root} do
      File.write!(
        Path.join(root, "lib/item.ex"),
        "defmodule Shop.Item do\n  def price(i), do: i\nend\n"
      )

      scans = Footprint.scan(root, ["lib/cart.ex", "lib/item.ex", "lib/gone.ex"])

      recorded =
        Footprint.recorded(scans, [], ["lib/item.ex", "lib/gone.ex"], ["lib/cart.ex"])

      assert %{"lib/item.ex" => %{"functions" => %{"*" => "file:" <> _sha}}} = recorded

      assert %{"lib/cart.ex" => %{"functions" => %{"#exports" => "exports:" <> _hash} = cart}} =
               recorded

      assert Map.keys(cart) == ["#around", "#exports"]
      assert Map.keys(recorded["lib/item.ex"]["functions"]) == ["*"]
      refute Map.has_key?(recorded, "lib/gone.ex")
      assert Footprint.stands?(recorded, current(root, recorded))

      # A function body of the exports file changes: it stands.
      File.write!(Path.join(root, "lib/cart.ex"), String.replace(@cart, "do: false", "do: nil"))
      assert Footprint.stands?(recorded, current(root, recorded))

      # Any change to the whole file brings it down.
      File.write!(
        Path.join(root, "lib/item.ex"),
        "defmodule Shop.Item do\n  def price(i), do: i * 1\nend\n"
      )

      refute Footprint.stands?(recorded, current(root, recorded))
    end

    test "a file of two modules falls with any function of it", %{root: root} do
      File.write!(Path.join(root, "lib/cart.ex"), @source)
      recorded = Footprint.record(root, [{"lib/cart.ex", Shop.Cart, :total, 1}])
      File.write!(Path.join(root, "lib/cart.ex"), @source <> "\n# trailing\n")
      assert Footprint.stands?(recorded, current(root, recorded))

      File.write!(Path.join(root, "lib/cart.ex"), String.replace(@source, "do: false", "do: nil"))
      refute Footprint.stands?(recorded, current(root, recorded))
    end

    test "a deleted file brings its footprint down", %{root: root} do
      recorded = Footprint.record(root, [{"lib/cart.ex", Shop.Cart, :total, 1}])
      File.rm!(Path.join(root, "lib/cart.ex"))
      refute Footprint.stands?(recorded, current(root, recorded))
    end

    test "current/2 parses only the files whose content changed", %{root: root} do
      recorded = Footprint.record(root, [{"lib/cart.ex", Shop.Cart, :total, 1}])
      assert %{"lib/cart.ex" => %{hashes: nil}} = current(root, recorded)

      File.write!(Path.join(root, "lib/cart.ex"), @cart <> "\n# trailing\n")
      assert %{"lib/cart.ex" => %{hashes: %{functions: _}}} = current(root, recorded)
      assert Footprint.stands?(recorded, current(root, recorded))
    end
  end

  # HOL-610, round 5: load code may call a module the test file defines (S2). Round 7d:
  # such a call is not provably outside the file (rule D), so the file counts whole.
  test "loads/1 counts whole a test file whose load code calls a helper module of it" do
    nested =
      "defmodule ZTest do\n  use ExUnit.Case\n\n  defmodule Limit do\n    def value, do: 5\n  end\n\n" <>
        "  Application.put_env(:shop, :limit, Limit.value())\n\n  test \"z\", do: assert(true)\nend\n"

    sibling =
      "defmodule ZLimit do\n  def value, do: 5\nend\n\ndefmodule ZTest do\n  use ExUnit.Case\n\n" <>
        "  Application.put_env(:shop, :limit, ZLimit.value())\n\n  test \"z\", do: assert(true)\nend\n"

    for file <- [nested, sibling] do
      refute loads(file) == loads(String.replace(file, "do: 5", "do: 10"))

      refute loads(file) ==
               loads(String.replace(file, "assert(true)", "assert(1 == 1)"))
    end

    # No load code: a helper module counts in no digest.
    plain =
      "defmodule ZTest do\n  use ExUnit.Case\n\n  defmodule Limit do\n    def value, do: 5\n  end\n\n" <>
        "  test \"z\", do: assert(Limit.value() == 5)\nend\n"

    assert loads(plain) == nil
  end

  # HOL-610, round 5: load code may read a constant through `Module` (S3).
  test "loads/1 keeps every constant when load code reads attributes through Module" do
    file = fn code ->
      "defmodule ShopTest do\n  use ExUnit.Case\n  @limit 5\n  #{code}\n\n  test \"t\", do: assert(1 == 1)\nend\n"
    end

    for code <- [
          "Application.put_env(:shop, :limit, Module.get_attribute(__MODULE__, :limit))",
          "Application.put_env(:shop, :attrs, Module.attributes_in(__MODULE__))",
          "__MODULE__ |> Module.get_last_attribute(:limit) |> Setup.set()"
        ] do
      refute {code, loads(file.(code))} ==
               {code, loads(String.replace(file.(code), "@limit 5", "@limit 10"))}
    end
  end

  # HOL-610, round 5: the load digest's cost and its last forms.
  test "loads/1 takes operators on constants and timer units as constants, and doctest_file" do
    file = fn code ->
      "defmodule ShopTest do\n  use ExUnit.Case\n  #{code}\n\n  test \"t\", do: assert(1 == 1)\nend\n"
    end

    for code <- [
          "@tag timeout: :timer.minutes(2)",
          "@moduletag timeout: 60 * 1000",
          "@tag timeout: div(120_000, 2) + rem(7, 2)",
          "@name \"a\" <> \"b\"",
          "@list [1] ++ [2] -- [1]",
          "@half 1 / 2",
          "doctest_file \"README.md\""
        ],
        do: assert({code, loads(file.(code))} == {code, nil})

    assert is_binary(loads(file.("@tag timeout: Setup.minutes(2)")))

    # A piped `Enum.each/2`, and a function of several clauses: its patterns and guards are
    # heads, and the tests it generates are not load code.
    piped = "Setup.cases() |> Enum.each(fn n ->\n    test \"n \#{n}\", do: assert(n > 0)\n  end)"

    assert loads(file.(piped)) !=
             loads(file.(String.replace(piped, "cases", "other")))

    assert loads(file.(piped)) ==
             loads(file.(String.replace(piped, "n > 0", "n > -1")))

    clauses =
      "Enum.each([1, 2], fn\n    1 -> test \"one\", do: assert(true)\n    n when n > 1 -> test \"n \#{n}\", do: assert(n > 0)\n  end)"

    refute loads(file.(clauses)) ==
             loads(file.(String.replace(clauses, "n > 1 ->", "n > 2 ->")))

    # A constant a comprehension keeps, read by load code, rests on its generators too.
    kept = "for n <- [1, 2] do\n    @limit 5\n  end\n  Setup.put(@limit)"

    refute loads(file.(kept)) ==
             loads(file.(String.replace(kept, "[1, 2]", "[1, 3]")))
  end

  # HOL-610, round 6: `Enum.each/2` runs each clause's body with that clause's heads (S2).
  test "loads/1 leaves out the tests an Enum.each block generates, clause by clause" do
    file = fn code ->
      "defmodule BTest do\n  use ExUnit.Case\n\n  #{code}\nend\n"
    end

    tagged =
      "Enum.each([2, 3], fn n ->\n    @tag n: n\n    test \"double \#{n}\" do\n      assert B.double(n) == n * 2\n    end\n  end)"

    two =
      "Enum.each([{1, 2}, {2, 4}], fn {i, o} ->\n    test \"a \#{i}\", do: assert(B.double(i) == o)\n    test \"b \#{i}\", do: assert(is_integer(B.double(i)))\n  end)"

    for code <- [tagged, two] do
      assert {code, loads(file.(code))} == {code, nil}
      edited = String.replace(code, "B.double(", "B.double(0 + ")
      assert {code, loads(file.(edited))} == {code, nil}
    end

    # Over generators the digest holds, a test body edit keeps it.
    called = String.replace(tagged, "[2, 3]", "Setup.cases()")
    assert is_binary(loads(file.(called)))

    assert loads(file.(called)) ==
             loads(file.(String.replace(called, "n * 2", "2 * n")))

    # A call moved from one clause to another changes it.
    moved = fn one, other ->
      "Enum.each([1, 2], fn\n    1 ->\n      #{one}\n      test \"one\", do: assert(true)\n\n    n ->\n      #{other}\n      test \"n \#{n}\", do: assert(n > 0)\n  end)"
    end

    refute loads(file.(moved.("Setup.wide!()", ":ok"))) ==
             loads(file.(moved.(":ok", "Setup.wide!()")))
  end

  # HOL-610, round 6: a helper counts whole only when load code outside it may call it (S3).
  test "loads/1 keeps a helper whole only when load code runs outside it" do
    point = fn y, fields ->
      "defmodule BTest do\n  use ExUnit.Case\n\n  defmodule Point do\n    defstruct #{fields}\n" <>
        "    def new(x), do: %Point{x: x, y: #{y}}\n  end\n\n" <>
        "  test \"double\", do: assert(B.double(Point.new(2).x) == 4)\nend\n"
    end

    # Its own struct is load code, but only the struct counts, not its functions.
    assert is_binary(loads(point.(0, "[:x, :y]")))
    assert loads(point.(0, "[:x, :y]")) == loads(point.(1, "[:x, :y]"))
    refute loads(point.(0, "[:x, :y]")) == loads(point.(0, "[:x, :y, :z]"))

    # Load code inside the helper and outside it, calling it: the helper is whole.
    self = fn v ->
      "defmodule ZTest do\n  use ExUnit.Case\n\n  defmodule Setup do\n    def limit, do: #{v}\n" <>
        "    Application.put_env(:shop, :seen, true)\n  end\n\n" <>
        "  Application.put_env(:shop, :limit, Setup.limit())\n\n  test \"z\", do: assert(true)\nend\n"
    end

    refute loads(self.(5)) == loads(self.(10))
  end

  # HOL-610, round 6: functions of `Module` that write, and read no attribute (nit 1).
  test "loads/1 keeps unread constants when load code only writes attributes through Module" do
    file = fn code ->
      "defmodule ShopTest do\n  use ExUnit.Case\n  @limit 5\n  #{code}\n\n  test \"t\", do: assert(1 == 1)\nend\n"
    end

    for code <- [
          "Module.register_attribute(__MODULE__, :cases, accumulate: true)",
          "Module.put_attribute(__MODULE__, :cases, Setup.cases())",
          "Module.add_doc(__MODULE__, 1, :def, {:f, 0}, [], \"f\")"
        ] do
      assert {code, loads(file.(code))} ==
               {code, loads(String.replace(file.(code), "@limit 5", "@limit 10"))}
    end

    # One not known to read nothing still reads every constant.
    code = "Setup.set(Module.open_attribute?(__MODULE__))"

    refute loads(file.(code)) ==
             loads(String.replace(file.(code), "@limit 5", "@limit 10"))
  end

  # HOL-610, round 6: the helper search stops at tests (nit 2), and a test module with a
  # compile hook counts whole (nit 3).
  test "loads/1 looks for helpers outside tests, and keeps a module with a compile hook whole" do
    inside =
      "defmodule ZTest do\n  use ExUnit.Case\n\n  Setup.wide!()\n\n" <>
        "  test \"z\" do\n    defmodule Inner do\n      def v, do: 5\n    end\n\n    assert Inner.v() == 5\n  end\nend\n"

    assert loads(inside) ==
             loads(String.replace(inside, "def v, do: 5", "def v, do: 6"))

    for hook <- [
          "@after_compile __MODULE__",
          "@before_compile __MODULE__",
          "@on_definition __MODULE__"
        ] do
      file = fn v ->
        "defmodule ZTest do\n  use ExUnit.Case\n\n  #{hook}\n" <>
          "  def __after_compile__(_env, _bytecode), do: Application.put_env(:shop, :limit, #{v})\n\n" <>
          "  test \"z\", do: assert(true)\nend\n"
      end

      assert {hook, is_binary(loads(file.(5)))} == {hook, true}
      refute {hook, loads(file.(5))} == {hook, loads(file.(10))}
    end
  end

  # HOL-610, round 6: each form that makes a module a test case, alone (nit 4).
  test "loads/1 takes a module with any one test form or a case template as a test case" do
    file = fn form, v ->
      "Setup.wide!()\n\ndefmodule ZTest do\n  #{form}\n  def v, do: #{v}\nend\n"
    end

    for form <- [
          "test \"z\", do: assert(true)",
          "property \"z\", do: assert(true)",
          "describe \"z\", do: test(\"y\", do: assert(true))",
          "doctest Shop",
          "use ExUnit.Case",
          "use Shop.DataCase, async: true"
        ] do
      assert {form, loads(file.(form, 5))} == {form, loads(file.(form, 6))}
    end

    # Any other module there is a helper, whole.
    for form <- ["use GenServer", "import Shop"] do
      refute {form, loads(file.(form, 5))} == {form, loads(file.(form, 6))}
    end
  end

  # HOL-610, round 7b: what such a file runs as it loads is reached in ways no narrower
  # rule reads, so it counts whole: an edit anywhere in it, a test included, is seen.
  test "loads/1 counts whole a test file with a compile hook or whose modules use one another" do
    test_case = "defmodule ZTest do\n  use ExUnit.Case\n"
    tests = "\n  test \"z\", do: assert(true)\nend\n"
    put = fn v -> "Application.put_env(:shop, :limit, #{v})" end

    files = [
      on_load:
        &(test_case <>
            "  @on_load :limit\n  def limit do\n    #{put.(&1)}\n    :ok\n  end\n" <> tests),
      put_attribute:
        &(test_case <>
            "  Module.put_attribute(__MODULE__, :after_compile, __MODULE__)\n" <>
            "  def __after_compile__(_env, _bytecode), do: #{put.(&1)}\n" <> tests),
      piped_put_attribute:
        &(test_case <>
            "  __MODULE__ |> Module.put_attribute(:after_compile, __MODULE__)\n" <>
            "  def __after_compile__(_env, _bytecode), do: #{put.(&1)}\n" <> tests),
      sibling_after_compile:
        &("defmodule ZTest.Hook do\n  def __after_compile__(_env, _bytecode), do: #{put.(&1)}\nend\n\n" <>
            test_case <> "  @after_compile ZTest.Hook\n" <> tests),
      sibling_before_compile:
        &("defmodule ZTest.Gen do\n  defmacro __before_compile__(_env) do\n    #{put.(&1)}\n" <>
            "    nil\n  end\nend\n\n" <> test_case <> "  @before_compile ZTest.Gen\n" <> tests),
      sibling_on_definition:
        &("defmodule ZTest.Def do\n  def on_def(_env, _kind, _name, _args, _guards, _body), do: " <>
            "#{put.(&1)}\nend\n\n" <>
            test_case <> "  @on_definition {ZTest.Def, :on_def}\n  def helper, do: 1\n" <> tests),
      sibling_use:
        &("defmodule ZTest.Setup do\n  defmacro __using__(_opts) do\n    #{put.(&1)}\n" <>
            "    quote do: :ok\n  end\nend\n\n" <> test_case <> "  use ZTest.Setup\n" <> tests),
      nested_use:
        &(test_case <>
            "  defmodule Setup do\n    defmacro __using__(_opts) do\n      #{put.(&1)}\n" <>
            "      quote do: :ok\n    end\n  end\n\n  defmodule Inner do\n    use Setup\n  end\n" <>
            tests),
      sibling_import:
        &("defmodule ZTest.Limits do\n  defmacro limit, do: #{&1}\nend\n\n" <>
            test_case <> "  import ZTest.Limits\n  @tag limit: 1\n" <> tests),
      sibling_require:
        &("defmodule ZTest.Limits do\n  defmacro limit, do: #{&1}\nend\n\n" <>
            test_case <> "  require ZTest.Limits\n" <> tests),
      import_module:
        &(test_case <>
            "  import Module, only: [get_attribute: 2]\n  @limit #{&1}\n" <>
            "  Application.put_env(:shop, :limit, get_attribute(__MODULE__, :limit))\n" <> tests)
    ]

    for {form, file} <- files do
      assert {form, is_binary(loads(file.(5)))} == {form, true}
      refute {form, loads(file.(5))} == {form, loads(file.(10))}
      # Whole: an edit to a test is seen too.
      refute {form, loads(file.(5))} ==
               {form, loads(String.replace(file.(5), "assert(true)", "assert(1 == 1)"))}
    end

    # A file of none of these keeps its narrow digest: a test edit is not seen, and a
    # `use`, `import` or `require` of a module of another file does not make it whole.
    plain =
      "defmodule ZTest do\n  use ExUnit.Case\n  use Shop.Setup\n  import Shop.Limits\n" <>
        "  require Logger\n  @moduletag :slow\n" <> tests

    assert loads(plain) == nil
    assert loads(String.replace(plain, "assert(true)", "assert(1 == 1)")) == nil
  end

  # HOL-610, round 7c: rules that do not rest on how a module is named. A module of the
  # file that defines a macro, `Module` named other than in a direct call, or a hook
  # callback by its default name makes the file whole, however the reference is written.
  test "loads/1 counts whole a test file however its modules name one another or Module" do
    test_case = "defmodule ZTest do\n  use ExUnit.Case\n"
    tests = "\n  test \"z\", do: assert(true)\nend\n"
    put = fn v -> "Application.put_env(:shop, :limit, #{v})" end
    using = &"  defmacro __using__(_opts) do\n    #{put.(&1)}\n    quote do: :ok\n  end\n"
    setup = &("defmodule ZTest.Setup do\n" <> using.(&1) <> "end\n\n")
    limits = &"defmodule ZTest.Limits do\n  defmacro limit, do: #{&1}\nend\n\n"
    hook = &"  def limit(_env, _bytecode), do: #{put.(&1)}\n"

    files = [
      alias_as_use:
        &(setup.(&1) <> test_case <> "  alias ZTest.Setup, as: S\n  use S\n" <> tests),
      multi_alias_use: &(setup.(&1) <> test_case <> "  use ZTest.{Setup}\n" <> tests),
      multi_alias_require:
        &(limits.(&1) <> test_case <> "  require ZTest.{Limits}\n  @tag :x\n" <> tests),
      multi_alias_import:
        &(limits.(&1) <> test_case <> "  import ZTest.{Limits}\n  @tag :x\n" <> tests),
      elixir_prefix: &(setup.(&1) <> test_case <> "  use Elixir.ZTest.Setup\n" <> tests),
      atom_named:
        &("defmodule :\"Elixir.ZTest.Setup\" do\n" <>
            using.(&1) <> "end\n\n" <> test_case <> "  use ZTest.Setup\n" <> tests),
      alias_module:
        &(test_case <>
            "  alias Module, as: M\n" <>
            "  M.put_attribute(__MODULE__, :after_compile, {__MODULE__, :limit})\n" <>
            hook.(&1) <> tests),
      apply_module:
        &(test_case <>
            "  apply(Module, :put_attribute, [__MODULE__, :after_compile, {__MODULE__, :limit}])\n" <>
            hook.(&1) <> tests),
      variable_module:
        &(test_case <>
            "  m = Module\n  m.put_attribute(__MODULE__, :after_compile, {__MODULE__, :limit})\n" <>
            hook.(&1) <> tests),
      sibling_macro:
        &(limits.(&1) <>
            test_case <>
            "  alias ZTest.Limits, as: L\n  require L\n\n  test \"l\", do: assert(L.limit() > 0)\n" <>
            tests),
      default_after_compile:
        &(test_case <>
            "  use Shop.Hooks\n  def __after_compile__(_env, _bytecode), do: #{put.(&1)}\n" <>
            tests)
    ]

    for {form, file} <- files do
      assert {form, is_binary(loads(file.(5)))} == {form, true}
      refute {form, loads(file.(5))} == {form, loads(file.(10))}

      refute {form, loads(file.(5))} ==
               {form, loads(String.replace(file.(5), "assert(true)", "assert(1 == 1)"))}
    end

    # A file of none of these keeps its narrow digest: an alias of a module of another
    # file and a direct call to `Module` do not make it whole.
    plain =
      test_case <>
        "  alias Shop.Setup, as: S\n  use S\n  def helper, do: Module.concat(S, Cart)\n" <> tests

    assert loads(plain) == nil
    assert loads(String.replace(plain, "assert(true)", "assert(1 == 1)")) == nil
  end

  # HOL-610, round 7d: deny by default. A test file counts whole unless every call and
  # module reference of its load code (test and describe names and unquote fragments
  # included) goes to a module outside the file.
  test "loads/1 counts whole a test file whose load code reaches into the file" do
    test_case = "defmodule ZTest do\n  use ExUnit.Case\n"
    tests = "\n  test \"z\", do: assert(true)\nend\n"
    put = fn v -> "Application.put_env(:shop, :limit, #{v})" end
    lim = &"defmodule ZTest.Lim do\n  def limit do\n    #{put.(&1)}\n    1\n  end\nend\n\n"

    test_mod =
      &("defmodule ZTest.A do\n  use ExUnit.Case\n  def set(_x), do: #{put.(&1)}\n" <>
          "  def set0, do: #{put.(&1)}\n  test \"a\", do: assert(true)\nend\n\n")

    using =
      &"  use ExUnit.CaseTemplate\n\n  using do\n    #{put.(&1)}\n    quote do: :ok\n  end\n"

    files = [
      test_name:
        &(lim.(&1) <>
            test_case <> "  test \"z \#{ZTest.Lim.limit()}\", do: assert(true)\n" <> tests),
      describe_name:
        &(lim.(&1) <>
            test_case <>
            ~S|  describe "d #{ZTest.Lim.limit()}" do
    test "y", do: assert(true)
  end
| <>
            tests),
      unquote_fragment:
        &(lim.(&1) <>
            test_case <>
            "  for n <- [1] do\n    test \"u\", do: assert(unquote(ZTest.Lim.limit()) == unquote(n))\n  end\n" <>
            tests),
      atom_case_template:
        &("defmodule :\"Elixir.ZTest.Case\" do\n" <>
            using.(&1) <> "end\n\ndefmodule ZTest do\n  use ZTest.Case\n" <> tests),
      chained_alias:
        &("defmodule ZTest.Support.Case do\n" <>
            using.(&1) <>
            "end\n\n" <>
            test_case <> "  alias ZTest.Support, as: S\n  alias S.Case, as: C\n  use C\n" <> tests),
      computed_atom_module:
        &(test_case <>
            "  m = String.to_atom(\"Elixir.Module\")\n" <>
            "  m.put_attribute(__MODULE__, :after_compile, {__MODULE__, :limit})\n" <>
            "  def limit(_env, _bytecode), do: #{put.(&1)}\n" <> tests),
      defdelegate_callback:
        &("defmodule ZTest.Hooks do\n  def after_compile(_env, _bytecode), do: #{put.(&1)}\nend\n\n" <>
            test_case <>
            "  use Shop.Hooks\n" <>
            "  defdelegate __after_compile__(env, bytecode), to: ZTest.Hooks, as: :after_compile\n" <>
            tests),
      computed_module_variable:
        &("defmodule ZTest.Other do\n  use ExUnit.Case\n  def limit, do: #{put.(&1)}\n" <>
            "  test \"o\", do: assert(true)\nend\n\n" <>
            test_case <> "  mod = Module.concat(ZTest, Other)\n  mod.limit()\n" <> tests),
      setup_unquote:
        &(lim.(&1) <>
            test_case <>
            "  for n <- [1] do\n    setup do\n      {:ok, n: unquote(ZTest.Lim.limit()) + unquote(n)}\n    end\n  end\n" <>
            tests),
      code_eval_hook:
        &(test_case <>
            "  Code.eval_string(\"Module.put_attribute(ZTest, :after_compile, {ZTest, :limit})\")\n" <>
            "  def limit(_env, _bytecode), do: #{put.(&1)}\n" <> tests),
      # HOL-610, round 7e, rule N: a module or function of the file handed to code outside
      # it, as data, a capture or an MFA.
      each_capture_testmod:
        &(test_mod.(&1) <> test_case <> "  Enum.each([1], &ZTest.A.set/1)\n" <> tests),
      task_mfa_testmod:
        &(test_mod.(&1) <> test_case <> "  Task.await(Task.async(ZTest.A, :set0, []))\n" <> tests),
      mfa_lib:
        &(test_mod.(&1) <> test_case <> "  Shop.Runner.run_mfa({ZTest.A, :set})\n" <> tests),
      capture_helper_testname:
        &(lim.(&1) <>
            test_case <>
            "  test \"n \#{Enum.each([1], &ZTest.Lim.limit/1)}\", do: assert(true)\n" <> tests),
      each_local_capture:
        &(test_case <>
            "  def set(_x), do: #{put.(&1)}\n  Enum.each([1], &set/1)\n" <> tests),
      own_module_data:
        &(test_mod.(&1) <>
            test_case <> "  @owned {ZTest.A, :set0}\n  Shop.Runner.run_mfa(@owned)\n" <> tests),
      own_capture:
        &(test_case <>
            "  @self &__MODULE__.f/1\n  def f(_x), do: #{put.(&1)}\n  Shop.Runner.run(@self)\n" <>
            tests),
      realias_testmod:
        &(test_mod.(&1) <>
            test_case <>
            "  alias ZTest.A, as: L\n  @one L.set(1)\n  alias Shop.Other, as: L\n" <> tests),
      alias_module_as:
        &("defmodule ZTest do\n  use ExUnit.Case\n\n  defmodule A do\n    use ExUnit.Case\n" <>
            "    def set(_x), do: #{put.(&1)}\n    test \"a\", do: assert(true)\n  end\n\n" <>
            "  alias __MODULE__, as: M\n  @one M.A.set(1)\n" <> tests),
      alias_atom_as_testmod:
        &(test_mod.(&1) <>
            test_case <> ~s|  alias :"Elixir.ZTest.A", as: L\n  @one L.set(1)\n| <> tests),
      require_as_testmod:
        &(test_mod.(&1) <> test_case <> "  require ZTest.A, as: L\n  @one L.set(1)\n" <> tests),
      defmodule_via_alias:
        &("alias ZTest.Support, as: S\n\ndefmodule S.A do\n  use ExUnit.Case\n" <>
            "  def set(_x), do: #{put.(&1)}\n  test \"a\", do: assert(true)\nend\n\n" <>
            test_case <> "  @one ZTest.Support.A.set(1)\n" <> tests),
      nested_shadow_app:
        &(test_case <>
            "  defmodule Application do\n    use ExUnit.Case\n" <>
            "    def put_env(_a, _k, _v), do: Elixir.#{put.(&1)}\n  end\n\n" <>
            "  Application.put_env(:x, :y, 1)\n" <> tests),
      defdelegate_to_sib:
        &(lim.(&1) <>
            test_case <>
            "  defdelegate cnt(x), to: (ZTest.Lim.limit(); Enum), as: :count\n" <> tests)
    ]

    # Every form, each seen whole: the edit to its body and an edit to a test both count.
    narrow =
      for {form, file} <- files,
          digest <- [loads(file.(5))],
          digest == nil or digest == loads(file.(10)) or
            digest == loads(String.replace(file.(5), "assert(true)", "assert(1 == 1)")),
          do: form

    assert narrow == []

    # Load code that provably goes outside the file keeps its narrow digest: a test edit
    # is not seen.
    controls = [
      for_literals: "  for n <- [1, 2] do\n    test \"n \#{n}\", do: assert(n > 0)\n  end\n",
      data_read:
        "  @data File.read!(\"test/data.txt\")\n  test \"d\", do: assert(@data != \"\")\n",
      async: "  use ExUnit.Case, async: true\n",
      lib_call: "  @limit Shop.Limits.max()\n  test \"l\", do: assert(@limit > 0)\n",
      # An unquote fragment is load code checked as any other: a variable and a stdlib call
      # are outside the file.
      unquote_variable:
        "  for n <- [1, 2] do\n    test \"u \#{n}\", do: assert(unquote(n) == unquote(Macro.escape(n)))\n  end\n",
      # A capture of a function outside the file, and fields of a variable or an
      # attribute, are outside the file too (round 7e).
      outside_capture: "  Enum.each([1], &Shop.Limits.check/1)\n",
      for_field:
        "  for c <- [%{n: 1, o: 2}] do\n    test \"double \#{c.n}\", do: assert(unquote(c.n) * 2 == unquote(c.o))\n  end\n",
      attribute_field: "  @cfg %{t: 1000}\n  @moduletag timeout: @cfg.t\n",
      runtime_quote:
        "  defp helper, do: 1\n  test \"q\", do: assert(Code.eval_quoted(quote(do: unquote(helper()) + 1)) == {2, []})\n"
    ]

    for {form, code} <- controls do
      file = test_case <> code <> tests

      assert {form, loads(file)} ==
               {form, loads(String.replace(file, "assert(true)", "assert(1 == 1)"))}
    end
  end

  # HOL-610, round 7d: deny by default. A module load code calls that no one knows counts
  # the file whole; by default only what the VM can load is known.
  test "loads/2 counts whole a test file whose load code calls an unknown module" do
    file =
      "defmodule ZTest do\n  use ExUnit.Case\n  Nope.Setup.put()\n  test \"t\", do: assert(true)\nend\n"

    edited = String.replace(file, "assert(true)", "assert(1 == 1)")
    refute Footprint.loads(file) == Footprint.loads(edited)
    assert Footprint.loads(file, fn _ -> true end) == Footprint.loads(edited, fn _ -> true end)

    known = &(&1 == Nope.Setup or LoadProof.loaded?(&1))
    assert Footprint.loads(file, known) == Footprint.loads(edited, known)

    # Whole, its strings are all of the file's.
    body = String.replace(file, "assert(true)", ~s|File.read!("b.txt")|)
    assert Footprint.load_names(body) == ["b.txt", "t"]
    assert Footprint.load_names(body, fn _ -> true end) == []
  end

  # HOL-610, round 7e, rule H: the narrow digest holds the text of all load code, the parts
  # of forms that otherwise run nothing as the file loads included; a literal or a
  # variable there is no code.
  test "loads/1 digests the load code in test names, setups, options and unquote fragments" do
    file = &"defmodule ZTest do\n  #{&1}\n\n  test \"z\", do: assert(true)\nend\n"
    put = &"Application.put_env(:shop, :limit, #{&1})"
    use_case = "use ExUnit.Case\n  "

    forms = [
      test_name: &(use_case <> "test \"z \#{#{put.(&1)}}\", do: assert(true)"),
      test_unquote: &(use_case <> "test \"u\", do: assert(unquote(#{put.(&1)}) == :ok)"),
      setup_unquote: &(use_case <> "setup do\n    _ = unquote(#{put.(&1)})\n    :ok\n  end"),
      describe_name:
        &(use_case <> "describe \"d \#{#{put.(&1)}}\" do\n    test \"y\", do: assert(true)\n  end"),
      setup_list: &(use_case <> "setup (#{put.(&1)}; [])"),
      use_options: &"use ExUnit.Case, async: (#{put.(&1)}; false)",
      import_options: &(use_case <> "import Shop, only: (#{put.(&1)}; [])"),
      defdelegate_to: &(use_case <> "defdelegate cnt(x), to: (#{put.(&1)}; Enum), as: :count"),
      def_unquote: &(use_case <> "def one, do: unquote(#{put.(&1)})")
    ]

    for {form, code} <- forms do
      digest = loads(file.(code.(5)))
      assert {form, is_binary(digest)} == {form, true}
      refute {form, digest} == {form, loads(file.(code.(10)))}
    end

    # No code: a literal name, a variable or its field in one, an attribute of literals.
    for code <- [
          use_case <> "test \"plain\", %{a: a}, do: assert(a)",
          use_case <> "setup [:a, :b]\n  setup_all :start\n  doctest Shop",
          use_case <>
            "for n <- [1, 2] do\n    test \"n \#{n}\", do: assert(unquote(n) > 0)\n  end",
          use_case <>
            "for c <- [%{n: 1}] do\n    describe \"d \#{c.n}\" do\n      test \"t \#{c.n}\", do: :ok\n    end\n  end",
          use_case <> "@cfg %{t: \"x\"}\n  test \"\#{@cfg.t}\", do: :ok",
          "use ExUnit.Case, async: true\n  import Shop, only: [total: 1]\n  alias Shop.Cart, as: C"
        ],
        do: assert({code, loads(file.(code))} == {code, nil})
  end

  # HOL-610, round 7d, rule E: the strings the load code of a test file holds, the paths it
  # may read; none from a test body, and none without load code.
  test "load_names/1 gives the strings of a test file's load code, sorted" do
    file = fn code ->
      "defmodule ZTest do\n  use ExUnit.Case\n  #{code}\n  test \"t\", do: File.read!(\"test/body.txt\")\nend\n"
    end

    reads =
      "Setup.put(File.read!(\"docs/b.txt\"), File.read!(\"LIMIT.md\"), File.read!(\"docs/b.txt\"))"

    assert load_names(file.(reads)) == ["LIMIT.md", "docs/b.txt"]

    # Round 7e: a plain sigil, and the external resources of a file that runs load code.
    sigils = ~S|Setup.put(File.read!(~s(docs/s.txt)), File.read!(~c"docs/c.txt"), ~s"x#{1}")|
    assert load_names(file.(sigils)) == ["docs/c.txt", "docs/s.txt"]
    resource = "@external_resource \"docs/r.txt\"\n  "
    assert load_names(file.(resource <> reads)) == ["LIMIT.md", "docs/b.txt", "docs/r.txt"]
    assert load_names(file.(resource <> "@tag :slow")) == []
    assert load_names(file.("@tag :slow")) == []
    assert load_names("defmodule ZTest do\n  test \"t\", do: :ok\nend\n") == []
    assert load_names("defmodule (") == []
  end

  # HOL-610, round 7b: a listing (`CompileInputs.listed/1`) rests on the names of the
  # files in its directory, not on their content. Round 7d: of any extension, as a
  # wildcard may match several (`docs/*.{md,livemd}`); a crash dump there counts too.
  @tag :tmp
  test "a directory listing rests on the names in it, not their content", %{tmp_dir: root} do
    File.mkdir_p!(Path.join(root, "docs"))
    File.write!(Path.join(root, "docs/d.md"), "iex> 1 + 1\n2\n")
    recorded = Footprint.recorded(Footprint.scan(root, ["docs/*"]), [], ["docs/*"])
    assert Map.keys(recorded) == ["docs/*"]
    assert Footprint.stands?(recorded, Footprint.current(root, [recorded]))

    File.write!(Path.join(root, "docs/d.md"), "iex> 1 + 2\n3\n")
    assert Footprint.stands?(recorded, Footprint.current(root, [recorded]))

    # A document of another extension counts.
    File.write!(Path.join(root, "docs/e.livemd"), "iex> 2 + 2\n4\n")
    refute Footprint.stands?(recorded, Footprint.current(root, [recorded]))
    File.rm!(Path.join(root, "docs/e.livemd"))

    File.write!(Path.join(root, "docs/e.md"), "iex> 2 + 2\n4\n")
    refute Footprint.stands?(recorded, Footprint.current(root, [recorded]))

    File.rm!(Path.join(root, "docs/e.md"))
    assert Footprint.stands?(recorded, Footprint.current(root, [recorded]))
    File.rm!(Path.join(root, "docs/d.md"))
    refute Footprint.stands?(recorded, Footprint.current(root, [recorded]))
  end
end
