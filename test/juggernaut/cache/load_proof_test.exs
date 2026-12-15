defmodule Juggernaut.Cache.LoadProofTest do
  # HOL-610, round 7d, rule D: each form of load code, both ways. A file with a sibling
  # module (`ZTest.Sib`), a function of its own (`lim/1`) and `code` in its test module's
  # body.
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Cache.LoadProof

  defp file(code) do
    "defmodule ZTest.Sib do\n  def x, do: 1\nend\n\n" <>
      "defmodule ZTest do\n  use ExUnit.Case\n\n  defp lim(n) when n > 0, do: n\n\n" <>
      code <> "\n\n  test \"t\", do: assert(lim(1) == 1)\nend\n"
  end

  # The modules known outside the file: `Ext` and those under it stand for the project's
  # lib, test/support and dependencies; any other must be one the VM can load.
  defp known?(module),
    do:
      module == Ext or String.starts_with?(Atom.to_string(module), "Elixir.Ext.") or
        LoadProof.loaded?(module)

  defp provable?(code) do
    {:ok, ast} = Sourceror.parse_string(file(code))
    LoadProof.provable?(ast, &known?/1)
  end

  # Each pair: what provably stays outside the file, and what does not.
  @pairs [
    remote: {"Ext.Lim.x()", "ZTest.Sib.x()"},
    alias: {"alias Ext.Sib, as: S\n  S.x()", "alias ZTest.Sib, as: S\n  S.x()"},
    plain_alias: {"alias Ext.Lim\n  Lim.x()", "alias ZTest.Sib\n  Sib.x()"},
    multi_alias: {"alias Ext.{Lim, Max}\n  Max.x()", "alias ZTest.{Other, Sib}\n  Sib.x()"},
    alias_options:
      {"alias Ext.Lim, warn: false\n  Lim.x()", "alias ZTest.Sib, warn: false\n  Sib.x()"},
    alias_atom:
      {~s|alias :"Elixir.Ext.Lim"\n  Lim.x()|, ~s|alias :"Elixir.ZTest.Sib"\n  Sib.x()|},
    alias_atom_as:
      {~s|alias :"Elixir.Ext.Lim", as: L\n  L.x()|, ~s|alias :"Elixir.ZTest.Sib", as: L\n  L.x()|},
    alias_atom_unknown:
      {~s|alias :"Elixir.Ext.Lim", as: L\n  L.x()|,
       ~s|alias :"Elixir.NoSuchXq.Zz", as: L\n  L.x()|},
    unknown: {"Ext.Lim.x()", "Nope.Lim.x()"},
    unknown_alias: {"alias Ext.Lim, as: L\n  L.x()", "L.x()"},
    unknown_erlang: {":timer.seconds(1)", ":nope_xq.x()"},
    unknown_atom: {~s|:"Elixir.Ext.Lim".x()|, ~s|:"Elixir.NoSuchXq.Zz".x()|},
    unknown_directive: {"use Ext.Case", "use Nope.Case"},
    use_multi_unknown: {"use Ext.{Lim}", "use Nope.{Lim}"},
    chained_alias:
      {"alias Ext.Deep, as: D\n  alias D.Lim, as: L\n  L.x()",
       "alias ZTest, as: Z\n  alias Z.Sib, as: L\n  L.x()"},
    elixir_prefix: {"Elixir.Ext.Lim.x()", "Elixir.ZTest.Sib.x()"},
    atom_module: {~s|:"Elixir.Ext.Lim".x()|, ~s|:"Elixir.ZTest.Sib".x()|},
    dynamic_stdlib: {"String.upcase(\"a\")", "String.to_atom(\"a\")"},
    dynamic_list: {"List.first([1])", "List.to_atom(~c\"a\")"},
    dynamic_module: {"Module.split(Ext)", "Module.concat(ZTest, Sib)"},
    dynamic_kernel: {"Kernel.inspect(1)", "Kernel.apply(Ext, :x, [])"},
    dynamic_function: {"Function.identity(1)", "Function.capture(Ext, :x, 0)"},
    dynamic_code: {"Code.ensure_loaded?(Ext)", "Code.eval_string(\"1\")"},
    dynamic_atom_target: {~s|:"Elixir.String".upcase("a")|, ~s|:"Elixir.String".to_atom("a")|},
    erlang: {":erlang.phash2(1)", ":erlang.binary_to_atom(\"a\", :utf8)"},
    erlang_other: {":timer.seconds(1)", ":erlang.apply(Ext, :x, [])"},
    value_target: {"Ext.Lim.x()", "mod = Ext.Lim\n  mod.x()"},
    module_target: {"Ext.Lim.x()", "__MODULE__.Sib.x()"},
    anonymous: {"inspect(1)", "f = &Ext.x/0\n  f.()"},
    apply: {"inspect(1)", "apply(Ext, :x, [])"},
    local: {"inspect(1)", "lim(1)"},
    test_name: {"test \"n \#{Ext.x()}\", do: :ok", "test \"n \#{ZTest.Sib.x()}\", do: :ok"},
    test_body: {"test \"b\", do: ZTest.Sib.x()", "test \"b \#{lim(1)}\", do: :ok"},
    describe_name:
      {"describe \"d \#{Ext.x()}\" do\n  end", "describe \"d \#{ZTest.Sib.x()}\" do\n  end"},
    setup_body: {"setup do\n    ZTest.Sib.x()\n  end", "setup ZTest.Sib.x()"},
    setup_context: {"setup context do\n    {:ok, context}\n  end", "setup lim(1)"},
    definition: {"def y, do: ZTest.Sib.x()", "@y ZTest.Sib.x()"},
    unquote_fragment:
      {"for n <- [1] do\n    test \"u\", do: assert(unquote(n) == 1)\n  end",
       "for n <- [1] do\n    test \"u\", do: assert(unquote(ZTest.Sib.x()) == n)\n  end"},
    unquote_splicing:
      {"for n <- [[1]] do\n    test \"s\", do: assert([unquote_splicing(n)] == [1])\n  end",
       "for n <- [[1]] do\n    test \"s\", do: assert([unquote_splicing(lim(n))] == [1])\n  end"},
    setup_unquote:
      {"for n <- [1] do\n    setup do\n      {:ok, n: unquote(n)}\n    end\n  end",
       "for n <- [1] do\n    setup do\n      {:ok, n: unquote(lim(n))}\n    end\n  end"},
    data_reference: {"@owned {Ext.Lim, :cached}", "@owned {ZTest.Sib, :cached}"},
    capture: {"@self &Ext.Lim.f/1", "@self &__MODULE__.lim/1"},
    # HOL-610, round 7e, rule N: any mention of a module or function of the file, in any
    # spelling, data and captures included; and an alias that cannot be followed.
    capture_local: {"Enum.each([1], &Ext.f/1)", "Enum.each([1], &lim/1)"},
    capture_own: {"Enum.each([1], &Ext.f/1)", "Enum.each([1], &ZTest.Sib.x/1)"},
    capture_self: {"Enum.each([1], &Ext.f/1)", "Enum.each([1], &__MODULE__.lim/1)"},
    capture_callee: {"_ = &Ext.f/0", "_ = &ZTest.Sib.x().y/0"},
    data_own: {"Ext.run({Ext.Lim, :x})", "Ext.run({ZTest.Sib, :x})"},
    data_self: {"Ext.run({Ext.Lim, :lim})", "Ext.run({__MODULE__, :lim})"},
    data_atom: {~s|Ext.run(:"Elixir.Ext.Lim")|, ~s|Ext.run(:"Elixir.ZTest.Sib")|},
    mfa_task: {"Task.async(Ext.Lim, :x, [])", "Task.async(ZTest.Sib, :x, [])"},
    mfa_rpc: {":rpc.call(node(), Ext.Lim, :x, [])", ":rpc.call(node(), ZTest.Sib, :x, [])"},
    module_itself:
      {"Module.put_attribute(__MODULE__, :x, 1)", "Module.put_attribute(ZTest.Sib, :x, 1)"},
    realias_after:
      {"alias Ext.Lim, as: L\n  L.x()", "alias Ext.Lim, as: L\n  L.x()\n  alias ZTest.Sib, as: L"},
    realias_before:
      {"alias Ext.Lim, as: L\n  L.x()", "alias ZTest.Sib, as: L\n  alias Ext.Lim, as: L\n  L.x()"},
    # Round 7e follow-up: an alias or a require with two `as:` options, which Elixir
    # compiles, is not followed.
    duplicate_as: {"alias Enum, as: E\n  E.count([])", "alias Enum, as: E, as: F\n  E.count([])"},
    duplicate_require_as: {"require Logger, as: L", "require Logger, as: L, as: M"},
    realias_same:
      {"alias Ext.Lim, as: L\n  alias Ext.Lim, as: L\n  L.x()",
       "alias Ext.Lim, as: L\n  alias Ext.Max, as: L\n  L.x()"},
    alias_module: {"alias Ext.Lim, as: M\n  M.x()", "alias __MODULE__, as: M\n  M.Sib.x()"},
    require_as: {"require Ext.Lim, as: L\n  L.x()", "require ZTest.Sib, as: L\n  L.x()"},
    defmodule_via_alias:
      {"alias Ext.Deep, as: D\n  defmodule D.Inner do\n  end\n  Ext.Deep.Other.x()",
       "alias Ext.Deep, as: D\n  defmodule D.Inner do\n  end\n  Ext.Deep.Inner.x()"},
    nested_shadow:
      {"defmodule Inner do\n  end\n  Application.get_env(:a, :b)",
       "defmodule Application do\n  end\n  Application.get_env(:a, :b)"},
    defdelegate_to:
      {"defdelegate cnt(x), to: Enum, as: :count",
       "defdelegate cnt(x), to: (ZTest.Sib.x(); Enum), as: :count"},
    defdelegate_own:
      {"defdelegate cnt(x), to: Enum, as: :count", "defdelegate y, to: ZTest.Sib, as: :x"},
    field_variable:
      {"for c <- [%{n: 1}] do\n    test \"f \#{c.n}\", do: :ok\n  end",
       "for c <- [%{n: 1}] do\n    test \"f \#{c.n()}\", do: :ok\n  end"},
    field_attribute:
      {"@cfg %{t: 1}\n  @moduletag timeout: @cfg.t", "@cfg Ext\n  @moduletag timeout: @cfg.t()"},
    def_unquote: {"def one, do: unquote(Ext.x())", "def one, do: unquote(ZTest.Sib.x())"},
    quote_fragment:
      {"test \"q\", do: quote(do: unquote(lim(1)))", "@q quote(do: unquote(lim(1)))"},
    attribute_name: {"@lim 5", "@lim lim(5)"},
    use: {"use Ext.Case", "use ZTest.Sib"},
    import: {"import Ext.Lim", "import Elixir.ZTest.Sib"},
    require: {"require Logger", ~s|require :"Elixir.ZTest.Sib"|},
    use_multi: {"use Ext.{Lim, Max}", "use ZTest.{Sib}"},
    use_value: {"use Ext.Lim", "mod = Ext.Lim\n  use mod"},
    use_atom: {~s|require :"Elixir.Logger"|, ~s|use :"Elixir.ZTest.Sib"|},
    module_name: {"defmodule Inner do\n  end", "defmodule __MODULE__.Inner do\n  end"},
    atom_module_name:
      {"defmodule Inner do\n  end", ~s|defmodule :"Elixir.ZTest.Inner" do\n  end|},
    nested_module:
      {"defmodule Inner do\n    def x, do: 1\n  end\n  Ext.Inner.x()",
       "defmodule Inner do\n    def x, do: 1\n  end\n  Inner.x()"}
  ]

  for {form, {provable, unprovable}} <- @pairs do
    test "#{form}: provable, and not" do
      assert {unquote(form), provable?(unquote(provable))} == {unquote(form), true}
      assert {unquote(form), provable?(unquote(unprovable))} == {unquote(form), false}
    end
  end

  test "unprovable/1 names what is not provable, in source order" do
    {:ok, ast} = Sourceror.parse_string(file("lim(1)\n  String.to_atom(\"a\")\n  ZTest.Sib.x()"))
    assert LoadProof.unprovable(ast, &known?/1) == [:lim, :to_atom, [:ZTest, :Sib]]

    {:ok, ast} = Sourceror.parse_string(file("mod = Ext\n  mod.x()\n  apply(Ext, :x, [])"))
    assert LoadProof.unprovable(ast, &known?/1) == [{:dynamic, :x}, :apply]

    {:ok, ast} = Sourceror.parse_string(file("Ext.x()"))
    assert LoadProof.unprovable(ast, &known?/1) == []

    {:ok, ast} = Sourceror.parse_string(file("Nope.Lim.x()\n  L.x()"))
    assert LoadProof.unprovable(ast, &known?/1) == [{:unknown, [:Nope, :Lim]}, {:unknown, [:L]}]
  end

  # Deny by default: a module the VM cannot load is unknown, unless the caller knows it.
  test "loaded?/1 is whether the VM can load a module" do
    assert LoadProof.loaded?(String)
    assert LoadProof.loaded?(:erlang)
    assert LoadProof.loaded?(:timer)
    refute LoadProof.loaded?(Nope.Lim)
    refute LoadProof.loaded?(:nope_xq)

    {:ok, ast} = Sourceror.parse_string(file("Ext.Lim.x()"))
    refute LoadProof.provable?(ast)
    {:ok, ast} = Sourceror.parse_string(file("String.upcase(\"a\")"))
    assert LoadProof.provable?(ast)
  end
end
