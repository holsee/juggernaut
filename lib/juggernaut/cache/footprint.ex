defmodule Juggernaut.Cache.Footprint do
  @moduledoc """
  Function hashes, and the footprint a cached result rests on (design notes §7.3).

  A function's hash is the SHA-256 of its module's *context* (every module-body
  expression that is not read as a function clause or a nested module, nor is a
  documentation attribute: `use`, `import`, `alias`, attributes, `defstruct`, a function
  whose name is computed, ...; `Juggernaut.Mutator.ModuleScan`) and all its clauses in
  source order, as Sourceror parses them with every node's metadata stripped. So a
  comment, a blank line or a layout change keeps the hash; an edit in the function, or in
  what its module gives it (an attribute it reads, an alias it calls through), changes it.

  An arity that a default argument makes resolves to the hash of the clauses that declare
  the default, and an anonymous function or a comprehension (`-run/1-fun-0-`) to the hash
  of the function whose clauses hold it. Any other function the source does not write
  (`__struct__/0`, a schemata copy) resolves to its module's context hash, and a module the
  file does not define (or a file that does not parse) to the hash of the whole file: never
  a hash that could stay the same while the code behind it changed.

  A footprint, as recorded in a cache entry, is `%{file => %{"sha" => content sha,
  "functions" => %{key => hash}}}`, keys as `key/3` makes them. It stands while every
  file's content is unchanged, or, where the content changed, every recorded function
  hashes the same. A file the footprint rests on whole (a compile-time input,
  `Juggernaut.Cache.CompileInputs`, or a document a file names, `Juggernaut.Cache.Docs`)
  is recorded under the key `*`, which names no function, so it stands only while the
  file is unchanged. A file it rests on only through an `export` dependency is recorded
  under `#exports`: the hash of each of its modules' contexts (where a struct and the
  attributes are) and the names of its functions, which stands while those are unchanged,
  whatever a function body becomes.

  Every file with a function in the footprint, or recorded under `#exports`, is recorded
  under `#around` too: the hash of the code around the file's functions
  (`Juggernaut.Cache.Surroundings`), which is compiled into them, or into its struct,
  though no function runs it.
  """

  alias Juggernaut.Cache.LoadProof
  alias Juggernaut.Cache.Surroundings
  alias Juggernaut.Mutator.ModuleScan

  # The key of a whole file in a footprint (`recorded/4`): it names no function or module,
  # so it resolves to `"file:"` and the file's content hash, which stands only while the
  # file is unchanged.
  @whole "*"

  # The key of a file's exports in a footprint (`recorded/4`): it names no function or
  # module either, and resolves to the hash of every module's context and the names of
  # every function (`resolve/2`), which an edit in a function body keeps.
  @exports "#exports"

  # The key of the code around a file's functions: `resolve/2` gives `hashes.around`.
  @around "#around"

  @type hashes :: %{
          sha: String.t(),
          around: String.t(),
          functions: %{String.t() => String.t()},
          modules: %{String.t() => String.t()}
        }
  @type recorded :: %{String.t() => %{String.t() => term()}}
  @type function_ref :: {file :: String.t(), module(), atom(), arity()}
  @typedoc "Each file of the footprints looked at: its content sha and, if needed, its hashes."
  @type current :: %{String.t() => %{sha: String.t(), hashes: hashes() | nil} | nil}

  @doc "The footprint key of a function: `\"Elixir.Mod|fun/arity\"`."
  @spec key(module() | String.t(), atom(), arity()) :: String.t()
  def key(module, fun, arity), do: "#{module_name(module)}|#{fun}/#{arity}"

  defp module_name(module) when is_atom(module), do: Atom.to_string(module)
  defp module_name(module) when is_binary(module), do: module

  @doc "The hashes of every function and module of `source`."
  @spec file(String.t()) :: hashes()
  def file(source) do
    sha = sha(source)
    base = %{sha: sha, around: "file:" <> sha, functions: %{}, modules: %{}}

    case Sourceror.parse_string(source) do
      {:ok, ast} ->
        infos = ModuleScan.modules(ast)
        around = ast |> Surroundings.of(infos) |> strip() |> digest()
        Enum.reduce(infos, %{base | around: around}, &add_module/2)

      {:error, _reason} ->
        base
    end
  end

  @doc """
  Whether `source` (a file's text) has a function to run as its module loads (`@on_load`,
  `Juggernaut.Cache.Surroundings.on_load?/1`).
  """
  @spec on_load?(String.t()) :: boolean()
  def on_load?(source) do
    with true <- String.contains?(source, ["on_load", "put_attribute"]),
         {:ok, ast} <- Sourceror.parse_string(source) do
      Surroundings.on_load?(ast)
    else
      _none -> false
    end
  end

  @doc """
  A digest of the code that `source` (a test file's text) runs as it loads, outside its
  tests (`Juggernaut.Cache.Surroundings.loads/1`), or nil when it runs none. A source that
  does not parse gives the digest of its content.
  """
  @spec loads(String.t(), (atom() -> boolean())) :: String.t() | nil
  def loads(source, known \\ &LoadProof.loaded?/1) do
    case Sourceror.parse_string(source) do
      {:ok, ast} ->
        case Surroundings.loads(ast, known) do
          [] -> nil
          code -> code |> strip() |> digest()
        end

      {:error, _reason} ->
        sha(source)
    end
  end

  @doc """
  The strings the code `source` (a test file's text) runs as it loads holds
  (`loads/1`), sorted: the paths of what it may read (HOL-610, round 7d, rule E). A path
  is seen when one plain string names it whole: a string literal, or a `~s`, `~S` or `~c`
  sigil without interpolation; and, when it runs any, the plain strings of the file's
  `@external_resource` attributes (round 7e). None when it runs none, or does not parse.
  """
  @spec load_names(String.t(), (atom() -> boolean())) :: [String.t()]
  def load_names(source, known \\ &LoadProof.loaded?/1) do
    with {:ok, ast} <- Sourceror.parse_string(source),
         [_ | _] = code <- Surroundings.loads(ast, known) do
      strings([code | resources(ast)])
    else
      _none -> []
    end
  end

  defp resources(ast) do
    {_ast, values} =
      Macro.prewalk(ast, [], fn
        {:@, _meta, [{:external_resource, _m, [value]}]} = node, acc -> {node, [value | acc]}
        node, acc -> {node, acc}
      end)

    values
  end

  defp strings(code) do
    {_code, strings} =
      Macro.prewalk(code, [], fn
        {:__block__, _meta, [string]} = node, acc when is_binary(string) ->
          {node, [string | acc]}

        {sigil, _meta, [{:<<>>, _m, [string]}, _modifiers]} = node, acc
        when sigil in [:sigil_s, :sigil_S, :sigil_c] and is_binary(string) ->
          {node, [string | acc]}

        node, acc ->
          {node, acc}
      end)

    strings |> Enum.uniq() |> Enum.sort()
  end

  defp add_module(info, acc) do
    name = Atom.to_string(info.module)
    context = info.context |> strip() |> digest()

    groups = Enum.group_by(info.clauses, &{&1.name, &1.arity})

    written =
      Map.new(groups, fn {{fun, arity}, clauses} ->
        {key(name, fun, arity), digest({context, strip(Enum.map(clauses, & &1.node))})}
      end)

    # An arity a default argument makes runs the clauses that declare it.
    defaults =
      for {{fun, arity}, clauses} <- groups,
          {^fun, fewer} <- Enum.flat_map(clauses, &ModuleScan.arities/1),
          not Map.has_key?(groups, {fun, fewer}),
          into: %{},
          do: {key(name, fun, fewer), Map.fetch!(written, key(name, fun, arity))}

    functions = Map.merge(defaults, written)

    %{
      acc
      | functions: Map.merge(acc.functions, functions),
        modules: Map.put(acc.modules, name, context)
    }
  end

  @doc """
  The hash of `key` in a file's `hashes`: the function's own, else its module's context
  hash, else `"file:"` and the file's content hash. The key `#exports` hashes every
  module's context and every function's name, or is the file's content hash when the file
  defines no module.
  """
  @spec resolve(hashes(), String.t()) :: String.t()
  def resolve(%{modules: modules} = hashes, @exports) when map_size(modules) > 0,
    do: "exports:" <> digest({modules, hashes.functions |> Map.keys() |> Enum.sort()})

  def resolve(hashes, @around), do: hashes.around

  def resolve(hashes, key) do
    module = key |> String.split("|", parts: 2) |> hd()

    Map.get(hashes.functions, key) || Map.get(hashes.functions, holder(key)) ||
      Map.get(hashes.modules, module) || "file:" <> hashes.sha
  end

  # The function whose clauses hold an anonymous function or a comprehension: the compiler
  # names them after it (`-run/1-fun-0-`, `-run/1-lc$^0/1-0-`). A function that
  # `defoverridable` renamed (`make (overridable 1)/0`) is its written one.
  defp holder(key) do
    key = String.replace(key, ~r{ \(overridable \d+\)/}, "/")

    case Regex.run(~r{\A([^|]*)\|-(.+?)/(\d+)-}, key) do
      [_key, module, fun, arity] -> "#{module}|#{fun}/#{arity}"
      nil -> key
    end
  end

  @doc """
  The footprint of `functions` (`{file, module, fun, arity}`, files relative to `root`)
  as the files under `root` are now. A file that cannot be read is left out, which no
  later footprint check can confirm, so callers record no entry for it (`complete?/2`).
  """
  @spec record(Path.t(), [function_ref()]) :: recorded()
  def record(root, functions) do
    files = functions |> Enum.map(&elem(&1, 0)) |> Enum.uniq()
    recorded(scan(root, files), functions)
  end

  @doc """
  The hashes of each of `files` (relative to `root`) as it is now, `nil` for a file that
  cannot be read. Each file is parsed once, in parallel, so a run that records many
  footprints over the same files (`recorded/2`) parses a file once, not once per
  footprint.
  """
  @spec scan(Path.t(), [String.t()]) :: %{String.t() => hashes() | nil}
  def scan(root, files) do
    files
    |> Enum.uniq()
    |> Task.async_stream(&{&1, scan_file(root, &1)}, ordered: false, timeout: :infinity)
    |> Map.new(fn {:ok, pair} -> pair end)
  end

  defp scan_file(root, file) do
    case read(root, file) do
      {:ok, source} -> hashes(file, source)
      {:error, _reason} -> nil
    end
  end

  # A path whose name is `*` is a directory's listing (`CompileInputs.listed/1`): the
  # sorted names of the files in it, not their content. One recorded before round 7d with
  # an extension (`docs/*.md`) reads only the names with it.
  defp read(root, file) do
    case listing(file) do
      {dir, ext} ->
        with {:ok, names} <- File.ls(Path.join(root, dir)),
             do:
               {:ok,
                names
                |> Enum.filter(&(ext == "" or Path.extname(&1) == ext))
                |> Enum.sort()
                |> Enum.join("\n")}

      nil ->
        File.read(Path.join(root, file))
    end
  end

  defp listing(file) do
    case Path.basename(file) do
      "*" <> ext -> {Path.dirname(file), ext}
      _name -> nil
    end
  end

  # A listing is not code: it rests on its content alone.
  defp hashes(file, source) do
    if listing(file) do
      sha = sha(source)
      %{sha: sha, around: "file:" <> sha, functions: %{}, modules: %{}}
    else
      file(source)
    end
  end

  @doc """
  The footprint of `functions` from `scans` (`scan/2` of their files), of the files
  `whole` names, each resting on its whole content, and of the files `exports` names,
  each resting on its exports (`resolve/2`). As in `record/2`, a file `scans` holds no
  hashes for (unreadable, or not scanned) is left out.
  """
  @spec recorded(
          %{String.t() => hashes() | nil},
          [function_ref()],
          [String.t()],
          [String.t()]
        ) :: recorded()
  def recorded(scans, functions, whole \\ [], exports \\ []) do
    keys =
      Enum.flat_map(functions, fn {file, module, fun, arity} ->
        [{file, key(module, fun, arity)}, {file, @around}]
      end)

    exported = Enum.flat_map(exports, &[{&1, @exports}, {&1, @around}])

    # juggernaut:ignore[operand_swap] order only: each file's keys become a map
    (keys ++ exported ++ Enum.map(whole, &{&1, @whole}))
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.flat_map(fn {file, keys} ->
      case Map.get(scans, file) do
        %{} = hashes -> [{file, recorded_file(hashes, keys)}]
        nil -> []
      end
    end)
    |> Map.new()
  end

  defp recorded_file(hashes, keys),
    do: %{"sha" => hashes.sha, "functions" => Map.new(keys, &{&1, resolve(hashes, &1)})}

  @doc "Whether `recorded` names every file of `functions`."
  @spec complete?(recorded(), [function_ref()]) :: boolean()
  def complete?(recorded, functions),
    do: Enum.all?(functions, &Map.has_key?(recorded, elem(&1, 0)))

  @doc """
  The current state of every file in `footprints` (recorded footprints): its content sha,
  and its hashes only when its content differs from a sha some footprint recorded. `nil`
  for a file that cannot be read.
  """
  @spec current(Path.t(), [recorded()]) :: current()
  def current(root, footprints) do
    footprints
    |> Enum.flat_map(fn footprint ->
      Enum.map(footprint, fn {file, rec} -> {file, rec["sha"]} end)
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Map.new(fn {file, shas} -> {file, current_file(root, file, shas)} end)
  end

  defp current_file(root, file, shas) do
    case read(root, file) do
      {:ok, source} ->
        sha = sha(source)
        hashes = if Enum.all?(shas, &(&1 == sha)), do: nil, else: hashes(file, source)
        %{sha: sha, hashes: hashes}

      {:error, _reason} ->
        nil
    end
  end

  @doc "Whether a recorded footprint stands against `current` (see the module doc)."
  @spec stands?(recorded(), current()) :: boolean()
  def stands?(recorded, current),
    do: Enum.all?(recorded, fn {file, rec} -> file_stands?(rec, Map.get(current, file)) end)

  defp file_stands?(_rec, nil), do: false
  defp file_stands?(%{"sha" => sha}, %{sha: sha}), do: true
  defp file_stands?(_rec, %{hashes: nil}), do: false

  defp file_stands?(%{"functions" => functions}, %{hashes: hashes}),
    do: Enum.all?(functions, fn {key, hash} -> resolve(hashes, key) == hash end)

  defp strip(ast) do
    Macro.prewalk(ast, fn
      {form, meta, args} when is_list(meta) -> {form, [], args}
      other -> other
    end)
  end

  defp digest(term), do: term |> :erlang.term_to_binary([:deterministic]) |> sha()

  @doc false
  @spec sha(iodata()) :: String.t()
  def sha(data), do: :sha256 |> :crypto.hash(data) |> Base.encode16(case: :lower)
end
