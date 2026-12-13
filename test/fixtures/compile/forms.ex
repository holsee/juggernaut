# Every mutant of this file must compile (Juggernaut.Mutator.CompileFormsTest, HOL-382):
# one of each special form whose options, clauses or bindings a mutant could break.
defmodule Forms do
  @moduledoc false

  def sum(xs), do: for(x <- xs, reduce: 0, do: (acc -> acc + x))

  def uniq(xs), do: for(x <- xs, uniq: true, do: x)

  def into(xs), do: for(x <- xs, into: %{}, do: {x, x})

  def counted(es, m), do: for(e <- es, (c = Map.get(m, e, 0)) < 3, do: {e, c})

  def reduced(xs) do
    for x <- xs, x > 0, reduce: {0, 0} do
      {n, total} when total > 100 -> {n, total}
      {n, total} -> {n + 1, total + x}
    end
  end

  def uniq_block(xs) do
    for x <- xs, uniq: true do
      x * 2
    end
  end

  def into_block(xs, prefix) do
    for {k, v} <- xs, v != nil, into: %{prefix => 0} do
      {k, v}
    end
  end

  def bits(s), do: for(<<c <- s>>, c != ?a, into: "", do: <<c + 1>>)

  def chained(xs), do: for(x <- xs, (y = x * 2) > 1 and y < 10, do: y)

  def bound(xs), do: for(x <- xs, {:ok, y} = {:ok, x + 1}, y > 2, z = y * 2, do: {y, z})

  def nested(xss), do: for(xs <- xss, x <- xs, x > 0, uniq: true, do: x)

  def with_else(a) do
    with {:ok, b} <- a,
         c = b + 1,
         true <- c > 2 do
      c
    else
      {:error, reason} when is_atom(reason) -> reason
      _other -> nil
    end
  end

  def with_inline(a), do: with({:ok, b} <- a, (c = b * 2) > 1, do: c, else: (_ -> 0))

  def receives(timeout) do
    receive do
      {:msg, n} when n in 1..9 -> n
      :stop -> :stopped
    after
      timeout * 1000 -> :timeout
    end
  end

  def receive_now do
    receive do
      x -> x
    after
      0 -> nil
    end
  end

  def tries(f) do
    try do
      f.(1)
    rescue
      e in [ArgumentError, KeyError] -> {:rescued, e}
      e in RuntimeError -> {:runtime, e}
      FunctionClauseError -> :clause
    catch
      :exit, reason when reason != :normal -> {:exit, reason}
      :throw, value -> {:thrown, value}
      kind, value -> {kind, value}
    else
      {:ok, v} -> v + 1
      other -> other
    after
      send(self(), :done)
    end
  end

  def implicit(f) do
    f.()
  rescue
    e in ArgumentError -> {:error, e}
  catch
    :exit, _ -> :exited
  else
    v -> {:ok, v}
  after
    :ok
  end

  def conditions(x, y) do
    a = if (z = x + 1) > 2 and y, do: z, else: 0
    b = unless (w = x * 2) < 1, do: w, else: 1

    c =
      cond do
        (v = x - 1) > 0 -> v
        true -> 0
      end

    d =
      case {x, y} do
        {n, true} when n > 0 -> n
        {_, false} -> 0
        _ -> -1
      end

    {a, b, c, d}
  end

  def funs(xs) do
    f = fn
      0 -> :zero
      n when n > 0 -> :pos
      _ -> :neg
    end

    Enum.map(xs, &(f.(&1) == :pos and &1 > 1))
  end
end
