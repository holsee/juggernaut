defmodule Juggernaut.MutatorPropertyTest do
  @moduledoc """
  Properties over a corpus (Juggernaut's own sources, the fixture project and programs
  generated from seeds): every mutant, patched into its file, parses and differs from the
  original; and every key survives an unrelated edit.
  """

  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Diff
  alias Juggernaut.Mutator

  @seeds 1..60

  # Forms found in notbot whose mutants once did not parse: a multi-line string, charlist,
  # sigil or heredoc as an operator's last operand inside a list or tuple, a literal under
  # a unary minus, and an atom key written with `=>`.
  @hard_forms ~S'''
  defmodule Hard do
    def a(x), do: [x == "a
  b", 2]
    def b(x), do: {x == ~c"ab
  cd", 1}
    def c, do: -0
    def d(t \\ -0.05), do: t
    def e(x), do: [x == ~w(client_composed
      uuid), 3]
    def f(x), do: x - -1.5 + (-2) - +3
    def g(x), do: [x <> """
    heredoc
    """, 4]
    def h(x), do: {x and "a\"
  b", 5}
    def i(x), do: [x == y() <> "c
  d", 6]
    def j(v), do: %{nil => v, :a => 1, b: 2}
  end
  '''

  defp corpus do
    files = Path.wildcard("lib/**/*.ex") ++ Path.wildcard("test/fixtures/*/lib/**/*.ex")

    Enum.map(files, &{&1, File.read!(&1)}) ++
      [{"hard_forms.ex", @hard_forms}] ++
      Enum.map(@seeds, &{"generated/#{&1}.ex", program(&1)})
  end

  defp mutants(file, source) do
    {:ok, result} = Mutator.mutate(file, source, Mutator.default_opts())
    result.mutants
  end

  defp bare(quoted) do
    Macro.prewalk(quoted, fn
      {form, meta, args} when is_list(meta) -> {form, [], args}
      other -> other
    end)
  end

  # Reads the project's own sources: in a mutation worker those are metamutants. About
  # 30,000 whole-file parses: under `mix gates.test` the unit lane shares the host with the
  # integration partitions, where it once took over 60 s.
  @tag :source_corpus
  @tag timeout: 300_000
  test "every mutant re-parses and differs from the original" do
    # Spread over the schedulers: the files are mutated a file each at once, then
    # re-parsed in batches of mutants, so one large file is not one long job.
    mutated = parallel(corpus(), fn {file, source} -> {file, source, mutants(file, source)} end)

    none =
      for {"generated/" <> _ = file, _source, []} <- mutated, do: "#{file} has no mutants"

    batches =
      for {file, source, mutants} <- mutated,
          batch <- Enum.chunk_every(mutants, 25),
          do: {file, source, batch}

    failures = none ++ Enum.concat(parallel(batches, &reparse_failures/1))
    assert failures == [], Enum.join(Enum.take(failures, 10), "\n\n")
  end

  defp parallel(items, fun) do
    items
    |> Task.async_stream(fun, timeout: :infinity)
    |> Enum.map(fn {:ok, value} -> value end)
  end

  defp reparse_failures({file, source, mutants}) do
    lines = String.split(source, "\n")
    original = source |> Code.string_to_quoted!(emit_warnings: false) |> bare()
    for mutant <- mutants, failure = reparse_failure(file, lines, original, mutant), do: failure
  end

  defp reparse_failure(file, lines, original, mutant) do
    patched = lines |> Diff.patch(mutant.location, mutant.replacement) |> Enum.join("\n")

    case Code.string_to_quoted(patched, emit_warnings: false) do
      {:ok, quoted} ->
        if bare(quoted) == original, do: "#{mutant.key} does not change #{file}:\n#{mutant.diff}"

      {:error, error} ->
        "#{mutant.key} does not parse in #{file}: #{inspect(error)}\n#{mutant.diff}"
    end
  end

  test "keys survive an unrelated edit before the function" do
    for seed <- @seeds do
      source = program(seed)

      edited =
        String.replace(
          source,
          "defmodule Gen do\n",
          "defmodule Gen do\n  @moduledoc false\n\n  def added(z), do: z * 3 + 1\n\n",
          global: false
        )

      before = source |> then(&mutants("g.ex", &1)) |> MapSet.new(& &1.key)
      later = edited |> then(&mutants("g.ex", &1)) |> MapSet.new(& &1.key)
      assert MapSet.subset?(before, later), "seed #{seed}"
    end
  end

  # A small random program: a module with a few functions built from a grammar of
  # expressions, patterns, guards and control forms.
  defp program(seed) do
    :rand.seed(:exsss, {seed, seed * 7, seed * 13})
    functions = Enum.map_join(1..3, "\n\n", &function/1)
    "defmodule Gen do\n  use GenServer\n  require Integer\n\n" <> functions <> "\nend\n"
  end

  defp function(n) do
    head =
      pick([
        "f#{n}(a, b)",
        "f#{n}({:ok, a}, [b | _])",
        "f#{n}(%{k: a}, b) when is_integer(b)",
        "f#{n}(a, a = b)"
      ])

    "  def #{head} do\n    x = #{expr(3)}\n    #{control()}\n  end"
  end

  defp control do
    pick([
      "if #{expr(2)}, do: #{expr(2)}, else: x",
      "case x do\n      {:ok, v} when v > 1 -> v + a\n      _ -> #{expr(2)}\n    end",
      "cond do\n      #{expr(1)} -> x\n      true -> #{expr(2)}\n    end",
      "with {:ok, v} <- g(x) do\n      v\n    else\n      _ -> #{expr(1)}\n    end",
      "Enum.map(x, fn y -> #{expr(2)} end)",
      "x |> Enum.filter(&(&1 > 0)) |> Enum.sort() |> List.first()"
    ])
  end

  defp expr(0), do: leaf()

  defp expr(depth) do
    pick([
      fn ->
        "#{expr(depth - 1)} #{pick(~w(+ - * / == != < <= > >= and or && || ++ <>))} #{expr(depth - 1)}"
      end,
      fn -> "#{pick(~w(min max div rem))}(#{expr(depth - 1)}, #{expr(depth - 1)})" end,
      fn ->
        "#{pick(~w(Enum.sum Enum.reverse String.upcase String.length Map.keys Enum.count))}(#{expr(depth - 1)})"
      end,
      fn -> "{#{expr(depth - 1)}, #{expr(depth - 1)}}" end,
      fn -> "[#{expr(depth - 1)}, #{leaf()}]" end,
      fn -> "%{k: #{expr(depth - 1)}}" end,
      fn -> "not #{expr(depth - 1)}" end,
      fn -> "(#{expr(depth - 1)})" end,
      fn -> "#{expr(depth - 1)} |> Map.get(:k, 0)" end,
      fn -> "\"s\#{#{expr(depth - 1)}}\"" end,
      fn -> leaf() end
    ]).()
  end

  @leaves ["a", "b", "x", "0", "1", "42", "1.5", "true", "false", "nil", ":ok", ":err"] ++
            [
              ~S("s"),
              "~s(t)",
              "~w(p q)",
              "~r/a+b/",
              "[]",
              "~D[2024-01-01]",
              "{:ok, a}",
              ~S("x\"y")
            ]

  defp leaf, do: pick(@leaves)

  defp pick(list), do: Enum.at(list, :rand.uniform(length(list)) - 1)
end
