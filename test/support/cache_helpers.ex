defmodule Juggernaut.CacheHelpers do
  @moduledoc """
  A small project on disk and the mutants, results and jobs of a run over it, for the
  result-cache tests (`Juggernaut.Cache`).

  `lib/shop.ex` defines `Shop.price/1`, `Shop.total/1` and `Shop.unused/1`;
  `test/shop_test.exs` and `test/other_test.exs` test them. The killed mutant sits in
  `total/1` and its job executed `total/1` and `price/1`; the surviving one sits in
  `unused/1` and was covered by `test/other_test.exs`.
  """

  alias Juggernaut.Cache
  alias Juggernaut.Cache.CompileInputs
  alias Juggernaut.Cache.Footprint
  alias Juggernaut.Mutant
  alias Juggernaut.Result
  alias Juggernaut.TestRef

  @source """
  defmodule Shop do
    @rate 2

    def price(x), do: x * @rate

    def total(xs), do: Enum.sum(Enum.map(xs, &price/1))

    def unused(x), do: x
  end
  """

  @shop_test """
  defmodule ShopTest do
    use ExUnit.Case
    test "total", do: assert(Shop.total([1]) == 2)
  end
  """

  @other_test """
  defmodule OtherTest do
    use ExUnit.Case
    test "unused", do: Shop.unused(1)
  end
  """

  @doc "The source of `lib/shop.ex`."
  @spec source() :: String.t()
  def source, do: @source

  @doc "Writes the project into a fresh directory and returns it."
  @spec project!() :: Path.t()
  def project! do
    root = Juggernaut.TestPaths.unique_tmp("jg-cache")
    write!(root, "lib/shop.ex", @source)
    write!(root, "test/shop_test.exs", @shop_test)
    write!(root, "test/other_test.exs", @other_test)
    write!(root, "test/test_helper.exs", "ExUnit.start()\n")
    write!(root, "priv/data.txt", "seed\n")
    write!(root, "config/config.exs", "import Config\n")
    write!(root, "mix.lock", "%{}\n")
    root
  end

  @doc "Writes `content` to `file` under `root`."
  @spec write!(Path.t(), String.t(), String.t()) :: :ok
  def write!(root, file, content) do
    path = Path.join(root, file)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
  end

  @doc "Each test file under `root` with its current hash."
  @spec test_hashes(Path.t()) :: %{String.t() => String.t()}
  def test_hashes(root) do
    for file <- ["test/shop_test.exs", "test/other_test.exs"], into: %{} do
      hash =
        case File.read(Path.join(root, file)) do
          {:ok, content} -> Footprint.sha(content)
          {:error, _reason} -> "missing"
        end

      {file, hash}
    end
  end

  @doc "The boot inventory of the two test files."
  @spec inventory() :: map()
  def inventory do
    %{
      {ShopTest, :"test total"} => %{file: "test/shop_test.exs", line: 3},
      {OtherTest, :"test unused"} => %{file: "test/other_test.exs", line: 3}
    }
  end

  @doc "The killed mutant (in `total/1`) and the surviving one (in `unused/1`)."
  @spec mutants() :: %{killed: Mutant.t(), survived: Mutant.t()}
  def mutants do
    %{
      killed: mutant("Shop.total/1:call:aaaa111", "Elixir.Shop|total/1|c0|p1|call:-|r1", :total),
      survived:
        mutant(
          "Shop.unused/1:return_value:bbbb222",
          "Elixir.Shop|unused/1|c0|p1|return_value:-|r2",
          :unused
        )
    }
  end

  defp mutant(id, key, fun) do
    %Mutant{
      id: id,
      key: key,
      file: "lib/shop.ex",
      module: Shop,
      function: {fun, 1},
      operator: :call,
      location: %{start: {1, 1}, end: {1, 2}}
    }
  end

  @doc "The results of the two mutants, as a gate run records them."
  @spec results() :: %{killed: Result.t(), survived: Result.t()}
  def results do
    killer = ref(ShopTest, :"test total", "test/shop_test.exs", :failed)

    %{
      killed: %Result{
        mutant_id: "Shop.total/1:call:aaaa111",
        status: :killed,
        kill_kind: :assertion,
        selection: :tests,
        tests: [killer],
        killed_by: killer,
        duration_ms: 31,
        worker: 1,
        control: :passed
      },
      survived: %Result{
        mutant_id: "Shop.unused/1:return_value:bbbb222",
        status: :survived,
        selection: :tests,
        tests: [ref(OtherTest, :"test unused", "test/other_test.exs", :passed)],
        duration_ms: 12,
        worker: 2
      }
    }
  end

  defp ref(module, name, file, outcome),
    do: %TestRef{
      id: "#{file}:3",
      module: module,
      name: name,
      file: file,
      line: 3,
      outcome: outcome
    }

  @doc "The functions the killed mutant's job executed with it on."
  @spec killed_footprint() :: [{String.t(), module(), atom(), arity()}]
  def killed_footprint,
    do: [
      {"lib/shop.ex", Shop, :total, 1},
      {"lib/shop.ex", Shop, :price, 1},
      {"deps/x/x.ex", X, :f, 0}
    ]

  @doc """
  The functions the surviving mutant's job executed with it on: `unused/1` itself and,
  as a collaborator whose use of its value could kill it, `price/1`.
  """
  @spec survived_footprint() :: [{String.t(), module(), atom(), arity()}]
  def survived_footprint,
    do: [{"lib/shop.ex", Shop, :unused, 1}, {"lib/shop.ex", Shop, :price, 1}]

  @doc "The jobs a run over the project would schedule now."
  @spec jobs() :: [map()]
  def jobs do
    %{killed: killed, survived: survived} = mutants()

    [
      %{mutant: killed, tests: [{ShopTest, :"test total"}]},
      %{mutant: survived, tests: [{OtherTest, :"test unused"}]}
    ]
  end

  @doc """
  A cache holding both mutants' entries, recorded at `commit` against `root` as it is,
  with the compile-time inputs `compile` (none by default).
  """
  @spec recorded(Path.t(), String.t(), String.t(), CompileInputs.t()) :: Cache.t()
  def recorded(root, globals \\ "g", commit \\ "c0ffee", compile \\ CompileInputs.new(%{}, %{})) do
    ctx = %{record_ctx(root, commit) | compile: compile}
    %{killed: killed, survived: survived} = mutants()
    results = results()
    {:ok, k} = Cache.entry(killed, results.killed, killed_footprint(), ctx)
    {:ok, s} = Cache.entry(survived, results.survived, survived_footprint(), ctx)
    Cache.put(%Cache{globals: globals}, %{killed.key => k, survived.key => s})
  end

  @doc "The recording context of a gate run at `commit`."
  @spec record_ctx(Path.t(), String.t()) :: Cache.record_ctx()
  def record_ctx(root, commit \\ "c0ffee") do
    %{
      root: root,
      tests: test_hashes(root),
      run_id: "20261124T100000Z-aaaa",
      commit: commit,
      paths: ["lib"],
      controlled?: true,
      compile: CompileInputs.new(%{}, %{})
    }
  end

  @doc "The lookup context against `root` as it is now."
  @spec lookup_ctx(Path.t(), [String.t()]) :: Cache.lookup_ctx()
  def lookup_ctx(root, invalid \\ []) do
    %{
      root: root,
      tests: test_hashes(root),
      inventory: inventory(),
      invalid_commits: MapSet.new(invalid)
    }
  end

  @doc "The keys of the mutants `Cache.lookup/3` reused."
  @spec reused_keys(Cache.t(), Path.t(), [String.t()]) :: [String.t()]
  def reused_keys(cache, root, invalid \\ []) do
    cache
    |> Cache.lookup(jobs(), lookup_ctx(root, invalid))
    |> Map.fetch!(:reused)
    |> Enum.map(&elem(&1, 0).mutant.key)
  end
end
