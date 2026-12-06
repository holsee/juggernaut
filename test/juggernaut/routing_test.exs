defmodule Juggernaut.RoutingTest do
  use Juggernaut.UnitCase, async: true

  import Juggernaut.MutatorHelpers

  alias Juggernaut.Routing

  defp originals(code, routing, families \\ [:integer, :atom, :string, :map, :relational]) do
    result = code |> module() |> mutate(families: families, routing: routing)
    {Enum.map(result.mutants, & &1.original) |> Enum.uniq(), result.routes}
  end

  describe "raw calls" do
    test "the installer's Ecto list keeps a query's language and mutates the query it is given" do
      routing = Routing.new([raw_calls: Juggernaut.Install.ecto_raw_calls()], false)

      code = """
      import Ecto.Query
      def direct(shop, n), do: where(base(shop + 1), [o], o.total > ^(n + 2))
      def piped(shop, n), do: base(shop + 3) |> where([o], o.total > ^(n + 4))
      def keyword(shop), do: order_by(base(shop + 5), desc: :total)
      def joined(q), do: join(base(q + 6), :inner, [o], i in "items", on: i.id == o.id + 7)
      def base(x), do: x
      """

      {originals, _routes} = originals(code, routing, [:arithmetic])
      # The query each macro is given is mutated, in the direct form as in a pipe; its
      # bindings, clauses and pinned values are kept as written.
      assert originals == ["shop + 1", "shop + 3", "shop + 5", "q + 6"]
    end

    test "notbot's three Ecto routes keep the macros' arguments as written" do
      routing =
        Routing.new(
          [
            raw_calls: [
              {Ecto.Query, :from},
              {Ecto.Schema, :schema},
              {Ecto.Schema, :embedded_schema}
            ]
          ],
          false
        )

      code = """
      use Ecto.Schema
      import Ecto.Query

      schema "posts" do
        field :title, :string, default: "x"
      end

      def recent(age) do
        from(p in "posts", where: p.age > 1 and p.age < ^age, select: %{id: p.id})
      end

      def other(x), do: x > 2
      """

      {originals, routes} = originals(code, routing)
      assert originals == ["x > 2", "2"]
      assert {Ecto.Query, :from} in routes
    end

    test "listed positions only, counting the piped value" do
      routing = Routing.new([raw_calls: [{Mod, :run, 3, [1]}]], false)
      {originals, _routes} = originals("def f(q), do: q |> Mod.run(1, 2)", routing, [:integer])
      assert originals == ["2"]
    end

    test "an entry without positions keeps the call's arguments, not the value piped in" do
      routing = Routing.new([raw_calls: [{Ecto.Query, :limit}]], false)

      code = """
      import Ecto.Query
      def f(xs), do: xs |> Enum.map(&(&1 + 1)) |> limit(10)
      def g(q), do: limit(q + 2, 20)
      """

      {originals, routes} = originals(code, routing, [:integer, :arithmetic])
      assert originals == ["(&1 + 1)", "1"]
      assert routes == [{Ecto.Query, :limit}]
    end

    test "position 0 is the piped value: listed, it keeps what is piped in as written" do
      routing = Routing.new([raw_calls: [{Ecto.Query, :limit, 2, [0]}]], false)
      code = "import Ecto.Query\ndef f(xs), do: xs |> Enum.map(&(&1 + 1)) |> limit(10)"
      {originals, _routes} = originals(code, routing, [:integer, :arithmetic])
      # Only the piped value is listed: the argument in the brackets is mutated.
      assert originals == ["10"]
    end

    test "a module-specific route does not match the module's own local function" do
      routing = Routing.new([raw_calls: [{T, :run}]], false)
      {originals, routes} = originals("def run(a), do: a\ndef f, do: run(1)", routing, [:integer])
      assert originals == ["1"]
      assert routes == []
    end

    test "a wildcard module matches any call of that name, local or remote" do
      routing = Routing.new([raw_calls: [{:*, :run}]], false)

      {originals, _routes} =
        originals("def run(a), do: a\ndef f, do: {run(1), X.run(2), go(3)}", routing, [:integer])

      assert originals == ["3"]
    end
  end

  describe "skip calls" do
    test "the call, its arguments and its piped upstream are never mutated" do
      routing = Routing.new([skip_calls: [{Repo, :all}]], false)
      code = "alias My.Repo, as: Repo\ndef f(x), do: {x |> where(1) |> Repo.all(), Enum.at(x, 2)}"

      # `Repo` is an alias of My.Repo here, so the skip entry for the bare Repo does not apply.
      {originals, _routes} = originals(code, routing, [:integer])
      assert originals == ["1", "2"]

      {originals, routes} =
        originals(String.replace(code, "alias My.Repo, as: Repo\n", ""), routing, [:integer])

      assert originals == ["2"]
      assert routes == [{Repo, :all}]
    end
  end

  describe "route/3 and matches?/3" do
    test "skip entries are checked before raw ones, and the deciding entry is returned" do
      routing = %Routing{skip: [{M, :f, 1}], raw: [{M, :f}]}
      ctx = %Juggernaut.Mutator.Context{module: T}
      call = %{module: M, fun: :f, arity: 1, form: :remote, args: [], node: nil}
      assert Routing.route(routing, call, ctx) == {:skip, {M, :f, 1}}
      assert Routing.route(routing, %{call | arity: 2}, ctx) == {{:raw, :all}, {M, :f}}
      assert Routing.route(routing, %{call | fun: :g}, ctx) == {:walk, nil}
    end
  end

  describe "the arid lane" do
    test "skips Logger, IO and :telemetry calls and arid_calls, and keeps raise messages raw" do
      routing = Routing.new([arid_calls: [{Audit, :log}]], true)

      code = """
      def f(a) do
        :telemetry.execute([:x], %{n: 1}, %{})
        Audit.log("a")
        g("kept")
        raise ArgumentError, "message"
      end
      """

      {originals, _routes} = originals(code, routing, [:string, :integer, :map])
      assert originals == [~S|"kept"|]
    end
  end
end
