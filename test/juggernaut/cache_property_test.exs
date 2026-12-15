defmodule Juggernaut.CachePropertyTest do
  @moduledoc """
  Invalidation properties of the result cache (plan S7, `DESIGN.md` §17 E7), over edits
  generated from seeds: each seed applies one to three edits, drawn from a catalogue
  where each edit says what it brings down, to a fresh copy of the
  `Juggernaut.CacheHelpers` project; a cached result must be reused exactly when no
  applied edit touches what it rests on.

  The catalogue: an edit outside any function (a comment, a blank line) keeps every entry;
  a new function brings down every entry whose job ran code of its file, as code can find
  a function by its name (HOL-610); an edit in a footprint function brings down every
  entry whose job ran it (`price/1` ran in both jobs, `total/1` in the kill's only); an
  edit in the survivor's function brings down the survivor only; an edit in what the module
  gives its functions (an attribute) brings down both; a change to the killing test file,
  or its deletion, brings down the kill only; a change to the survivor's test file brings
  down the survivor only; a change to `priv/`, `config/`, `mix.lock`, the test helper or
  the config fingerprint (the globals), or a weakening finding for the entries' commit,
  brings down every entry.
  """

  use Juggernaut.UnitCase, async: true

  import Juggernaut.CacheHelpers

  alias Juggernaut.Cache
  alias Juggernaut.Coverage.Index

  @seeds 1..40
  @killed "Elixir.Shop|total/1|c0|p1|call:-|r1"
  @survived "Elixir.Shop|unused/1|c0|p1|return_value:-|r2"
  @both MapSet.new([@killed, @survived])

  # Each edit: {name, what it brings down (:none, :killed, :survived, :all), fun}. A fun
  # takes the project root and a random integer and returns `:ok`, or `{:fingerprint,
  # new}` / `:weakened` for the changes that are not files.
  defp catalogue do
    [
      {:comment, :none, &replace(&1, "def total", "# note #{&2}\n  def total")},
      {:new_function, :all,
       &replace(&1, "def price", "def extra#{&2}(y), do: y + #{&2}\n\n  def price")},
      {:blank_lines, :none,
       fn root, _n -> replace(root, "defmodule Shop do\n", "defmodule Shop do\n\n\n") end},
      {:footprint_price, :all, &replace(&1, "x * @rate", "x * @rate + #{&2}")},
      {:footprint_total, :killed, &replace(&1, "Enum.sum(", "Enum.sum([#{&2}] ++ ")},
      {:survivor_function, :survived, &replace(&1, "do: x\n", "do: {x, #{&2}}\n")},
      {:module_attribute, :all, &replace(&1, "@rate 2", "@rate #{&2 + 3}")},
      {:killer_test, :killed, &append(&1, "test/shop_test.exs", "# edit #{&2}\n")},
      {:killer_test_deleted, :killed,
       fn root, _n -> File.rm!(Path.join(root, "test/shop_test.exs")) end},
      {:covering_test, :survived, &append(&1, "test/other_test.exs", "# edit #{&2}\n")},
      {:priv, :all, &append(&1, "priv/data.txt", "more #{&2}\n")},
      {:config, :all, &append(&1, "config/config.exs", "# #{&2}\n")},
      {:mix_lock, :all, &append(&1, "mix.lock", "# #{&2}\n")},
      {:test_helper, :all, &append(&1, "test/test_helper.exs", "# #{&2}\n")},
      {:fingerprint, :all, fn _root, n -> {:fingerprint, "fp#{n}"} end},
      {:weakened, :all, fn _root, _n -> :weakened end}
    ]
  end

  defp replace(root, from, to) do
    path = Path.join(root, "lib/shop.ex")
    content = File.read!(path)
    true = String.contains?(content, from)
    File.write!(path, String.replace(content, from, to, global: false))
  end

  defp append(root, file, text), do: File.write!(Path.join(root, file), text, [:append])

  defp globals(root, fingerprint) do
    tests = ["test/shop_test.exs", "test/other_test.exs"]
    index = Index.current(root, ["test"], tests, ["lib/shop.ex"])
    Cache.globals(root, fingerprint, index.globals, Cache.data_digest(root, []))
  end

  # Applies the edits; returns the keys expected to be reused and how to look up.
  defp apply_edits(root, edits) do
    Enum.reduce(edits, {@both, "fp0", []}, fn {_name, downs, fun}, {expected, fp, invalid} ->
      n = :rand.uniform(1000)

      {fp, invalid} =
        case fun.(root, n) do
          {:fingerprint, new} -> {new, invalid}
          :weakened -> {fp, ["c0ffee"]}
          _ok -> {fp, invalid}
        end

      {MapSet.difference(expected, brought_down(downs)), fp, invalid}
    end)
  end

  defp brought_down(:none), do: MapSet.new()
  defp brought_down(:killed), do: MapSet.new([@killed])
  defp brought_down(:survived), do: MapSet.new([@survived])
  defp brought_down(:all), do: @both

  test "a cached result is reused exactly when no edit touched what it rests on" do
    # The seeds are independent (each has its own project and random state): a seed per
    # scheduler at once.
    failures =
      @seeds
      |> Task.async_stream(&seed_failure/1, timeout: :infinity)
      |> Enum.flat_map(fn {:ok, failure} -> List.wrap(failure) end)

    assert failures == [], Enum.join(failures, "\n")
  end

  defp seed_failure(seed) do
    :rand.seed(:exsss, {seed, seed * 7, seed * 13})
    root = project!()

    try do
      path = Path.join(root, "_build/juggernaut/cache/results")
      :ok = Cache.write(path, recorded(root, globals(root, "fp0")))

      edits = Enum.take_random(catalogue(), :rand.uniform(3))
      {expected, fp, invalid} = apply_edits(root, edits)

      reused =
        path |> Cache.load(globals(root, fp)) |> reused_keys(root, invalid) |> MapSet.new()

      if reused != expected,
        do:
          "seed #{seed}, edits #{inspect(Enum.map(edits, &elem(&1, 0)))}: " <>
            "reused #{inspect(MapSet.to_list(reused))}, expected #{inspect(MapSet.to_list(expected))}"
    after
      File.rm_rf!(root)
    end
  end

  test "every edit of the catalogue is drawn by some seed" do
    drawn =
      for seed <- @seeds, reduce: MapSet.new() do
        acc ->
          :rand.seed(:exsss, {seed, seed * 7, seed * 13})
          edits = Enum.take_random(catalogue(), :rand.uniform(3))
          MapSet.union(acc, MapSet.new(edits, &elem(&1, 0)))
      end

    assert drawn == MapSet.new(catalogue(), &elem(&1, 0))
  end
end
