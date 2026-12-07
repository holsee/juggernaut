# The walk's corpus (Juggernaut.Mutator.WalkCorpusTest): one of each form the walk tells
# apart, so the golden file walk_corpus.txt pins every mutant it offers here. Never compiled.
defmodule Corpus do
  @moduledoc "Forms."
  @limit 10
  @names [a: 1, b: "two"]
  @pattern %{kind: :x}

  defstruct name: "n", size: 0

  def defaults(x, y \\ 1 + 2, z \\ [k: 3]), do: {x + y, z}

  def heads(0, acc), do: acc
  def heads([h | t], acc) when is_integer(h) and h > 1, do: heads(t, acc + h)
  def heads(%{id: id, tags: [_ | _]} = m, acc) when map_size(m) > 2, do: {id, acc}
  def heads(%__MODULE__{name: "n" <> rest}, _acc), do: rest
  def heads(<<a::8, rest::binary-size(2), _::binary>>, acc), do: {a, rest, acc - 1}
  def heads({:ok, [1, 2 | _]}, {_, b}), do: b * 2
  def heads("lit", ~c"cl"), do: :lit

  def pinned(x, y) do
    ^x = y
    {^x, z} = {y, 3}
    [a, b | rest] = [z, 4, 5]
    %{k: ^a, l: c} = %{k: a, l: b + 1}
    <<d::16>> = <<1, 2>>
    {rest, c, d}
  end

  def control(x) do
    case x do
      {:ok, v} when v > 0 and v < @limit -> v * 2
      [y | _] -> if y, do: 1, else: 2
      %{a: a} -> unless a == nil, do: a
      _ -> cond do
        x == 1 -> :one
        is_list(x) or is_map(x) -> :many
        true -> nil
      end
    end
  end

  def withs(m) do
    with {:ok, a} when a >= 0 <- Map.fetch(m, :a),
         b = a + 1,
         {:ok, c} <- Map.fetch(m, :c) do
      a + b + c
    else
      :error -> {:error, "missing"}
      {:ok, _} -> :negative
    end
  end

  def comprehensions(xs, s) do
    a = for x <- xs, x > 0, {y, z} = {x, x * 2}, do: y + z
    b = for <<c <- s>>, c != ?a, into: "", do: <<c + 1>>
    c = for x <- xs, reduce: 0 do
      acc when acc > 100 -> acc
      acc -> acc + x
    end
    d = for {k, v} when v > 1 <- @names, uniq: true, do: k
    {a, b, c, d}
  end

  def tries(f) do
    try do
      f.(1)
    rescue
      e in [ArgumentError, KeyError] -> {:rescued, e}
      RuntimeError -> :runtime
    catch
      :exit, reason when reason != :normal -> {:exit, reason}
      value -> {:thrown, value}
    else
      {:ok, v} -> v + 1
      other -> other
    after
      send(self(), :done)
    end
  end

  def receives(t) do
    receive do
      {:msg, n} when n in 1..9 -> n
      :stop -> :stopped
    after
      t * 1000 -> :timeout
    end
  end

  def funs(xs) do
    add = fn
      a, b when a > b -> a - b
      a, b -> a + b
    end

    xs
    |> Enum.map(&(&1 * 3))
    |> Enum.filter(&match?({:ok, _}, &1))
    |> Enum.reduce(0, add)
    |> then(&Kernel.max(&1, 1))
    |> Integer.to_string()
    |> String.pad_leading(4, "0")
  end

  def captures(m) do
    {&String.upcase/1, &Map.get(m, &1, :none), &is_nil/1, &{&1, 2}}
  end

  def data(m, s) do
    %{
      map: %{m | a: 1, b: [c: 2]},
      struct: %__MODULE__{size: 3},
      update: %__MODULE__{struct(__MODULE__) | name: "x"},
      list: [1, 2 | [3]] ++ [4] -- [2],
      range: 1..10//2,
      text: "a#{s}b" <> ~s(c) <> String.duplicate("d", 2),
      words: ~w(a b)a,
      regex: Regex.match?(~r/a+/i, s) and s =~ "b",
      tuple: {:x, -1, not true, !false, nil, 1.5, ?c, 0x1F},
      keyword: [timeout: 5_000, retries: 3],
      nested: Map.get(m, :key, %{}) |> Map.put(:k, @pattern)
    }
  end

  def bools(a, b, c) do
    (a && b) || (c and not a) or (b in [1, 2] and c not in [3]) or a === b or a != c
  end

  def dynamic(mod, fun, m) do
    {mod.run(1), apply(mod, fun, [2]), m.field, m.(3), Kernel.+(4, 5), __MODULE__.funs([6])}
  end

  def quoted(x) do
    quote do
      unquote(x) + 1
    end
  end

  defmacro mac(x), do: quote(do: unquote(x) * 2)

  defp priv(x) when x in [:a, :b], do: x
  defp priv(_), do: :other

  def calls(x), do: priv(x) |> to_string() |> String.length() |> Kernel.+(1)

  # Patterns of every shape, where a literal in them is offered.
  def guarded({:ok, "s"} = t, n) when n > 0, do: {t, n}
  def defaulted({:ok, x} \\ {:ok, 1}, [y | _] \\ ["d"]), do: {x, y}
  def twice(x, x), do: :same
  def twice([a, {b, %{k: a}}], <<b::8>>), do: {a, b}
  def twice({:ok, ^a, @limit, c}, [c | _]), do: c

  def shapes(x, w) do
    {v, v} = x
    {:ok, ^w} = {:ok, v}

    case x do
      {:a, :b, :c} -> 1
      [:h | :t] -> 2
      [:one, "two"] -> 3
      %{"s" => [:n], k: :v} -> 4
      %Corpus{name: :n} -> 5
      <<"pre", _::binary>> -> 6
      "pre" <> _ -> 7
      {:p, :q} = whole -> whole
      {z, z, ^w} -> z
      <<1::8, :x>> -> 8
      ~c"cl" -> 9
      _ -> 0
    end
  end

  def arrows(xs) do
    one = fn {:ok, v} -> v end
    two = fn {:ok, v}, :x -> v; {:error, _}, y when y > 1 -> y end
    for {k, k} <- xs, {:ok, n} = {:ok, k + 1}, do: {one.(n), two.(n, 2)}
  end

  def implicit(f) do
    f.(:go)
  rescue
    e in ArgumentError -> {:arg, e}
  catch
    :throw, :ball -> :caught
  else
    {:ok, :v} -> :fine
    other -> {:other, other}
  after
    send(self(), 1)
  end

  def statements(x) do
    send(self(), {:first, 1})
    IO.inspect(x + 2)
    wrap(do: 3, else: 4)
    wrap do
      5
    else
      6
    end
    :done
  end

  def pieces(m, n, s) do
    {
      "a#{s <> "b"}c#{n + 1}",
      <<255::8, (n + 1)::16, s::binary>>,
      elem({m, 2}, 0).key,
      fetch(:f).(3),
      unquote(:fname)(n, 4),
      %{"k" => 1, 2 => :two, :a => 3, nil => 4},
      %{Map.new([{1, 2}]) | a: 5},
      Map.get(m, :k, 6)
    }
  end

  def piped(x, opts) do
    x
    |> case do
      {:ok, 1} -> :one
      _ -> :other
    end
    |> if(opts)
  end

  def tail_try(f) do
    try do
      f.(1)
    after
      send(self(), :after)
    end
  end
end
