defmodule Juggernaut.Peer.Footprint do
  @moduledoc """
  Which of the project's functions a job executed (design notes §7.3): the footprint a
  cached kill rests on.

  Recorded with call-count tracing in a trace session of its own
  (`docs/dependencies/trace-call-count.md`), so it never touches the default session a
  test may use, and no process needs trace flags. The first measured job of a worker
  loads every module of the project's applications whose source is under the worker's
  directory (the sandbox), and turns call counting on for each, once; every measured job
  then sets the counters to zero, runs, and reads the functions whose count rose.

  A function whose counting is off when read (its module was loaded again during the
  job) makes the footprint `:incomplete`: the controller then records no cache entry,
  never one resting on part of what ran. What ran as the worker started counts every
  function of such a module as run instead (`take_boot/0`).

  What ran as the worker started is counted too (`arm_boot/1`, `take_boot/0`): from before
  the app starts until the test files are loaded. A GenServer's `init/1`, or a closure made
  then, runs in no job, yet every job sees what it did, so every cached result rests on it
  (`Juggernaut.Engine.Reuse`).

  This module runs inside workers and is never mutated.
  """

  alias Juggernaut.Cache.Footprint, as: CacheFootprint
  alias Juggernaut.Peer.Boot

  @key {__MODULE__, :armed}
  @name :juggernaut_footprint
  @root {__MODULE__, :root}
  @later {__MODULE__, :later}

  @type function_ref :: {String.t(), module(), atom(), arity()}

  @doc """
  Runs `fun` and returns `{its result, the footprint}` when `measure?`, else
  `{its result, nil}`. The footprint is a list of `{source, module, fun, arity}` (sources
  relative to the root, `root/0`) or `:incomplete`. `apps` are the project's
  applications.
  """
  @spec measure(boolean(), [atom()], (-> result)) ::
          {result, [function_ref()] | :incomplete | nil}
        when result: term()
  def measure(false, _apps, fun), do: {fun.(), nil}

  def measure(true, apps, fun) do
    %{session: session} = armed = :persistent_term.get(@key, nil) || arm(modules_of(apps))
    :trace.function(session, {:_, :_, :_}, :restart, [:call_count])
    result = fun.()
    {result, read(armed, :job)}
  end

  @doc """
  Arms call counting for the project's applications (`Juggernaut.Peer.Boot.state/0`)
  and returns `:ok`; a no-op once armed. The worker calls it before a measured job.
  """
  @spec arm_apps() :: :ok
  def arm_apps do
    Boot.state().apps |> modules_of() |> arm()
    :ok
  end

  @doc """
  Arms call counting for `apps` before they start, so that `take_boot/0` gives what ran
  from here on. A module with an `@on_load` function is left for `load_later/0`. Returns
  `:ok`.
  """
  @spec arm_boot([atom()]) :: :ok
  def arm_boot(apps) do
    # The sandbox, where the worker starts: a test may leave the working directory elsewhere.
    :persistent_term.put(@root, File.cwd!())
    # A module's `@on_load` function runs as it loads: such modules load later, once the
    # app has started and the test helper has run (`load_later/0`).
    {later, first} =
      apps
      |> Enum.flat_map(&List.wrap(Application.spec(&1, :modules)))
      |> Enum.split_with(&on_load?/1)

    %{session: session} = first |> Enum.filter(&Code.ensure_loaded?/1) |> arm()
    # Arming calls each module's `module_info/1`: none of that ran as the app started.
    :trace.function(session, {:_, :_, :_}, :restart, [:call_count])
    :persistent_term.put(@later, later)
    :ok
  end

  @doc """
  Loads the modules with an `@on_load` function that `arm_boot/1` left, and counts them
  from then on; `:ok`. The worker calls it once the test helper and the test files have
  loaded, with counting on: what the function calls is then in what started, and it runs
  after the app's start and the helper as it would on first use without counting (it may
  read what `start/2` or the helper set). A module the app or the helper used first has
  loaded by then, uncounted.
  """
  @spec load_later() :: :ok
  def load_later do
    later = :persistent_term.get(@later, [])
    :persistent_term.erase(@later)
    later |> Enum.filter(&Code.ensure_loaded?/1) |> arm_more()
    :ok
  end

  # Whether the source `module` was compiled from has an `@on_load` function, as the
  # cache reads it (`Juggernaut.Cache.Footprint.on_load?/1`), read without loading it.
  defp on_load?(module) do
    with beam when is_list(beam) <- :code.which(module),
         {:ok, {^module, [compile_info: info]}} <- :beam_lib.chunks(beam, [:compile_info]),
         source when is_list(source) <- info[:source],
         {:ok, text} <- File.read(source) do
      CacheFootprint.on_load?(text)
    else
      _unknown -> false
    end
  end

  # Counts `modules` too, from now on (their `module_info/1` called before), but those
  # counted already.
  defp arm_more([]), do: :ok

  defp arm_more(modules) do
    %{session: session, functions: functions} = armed = :persistent_term.get(@key)
    counted = MapSet.new(functions, &elem(&1, 0))
    root = root()

    more =
      for module <- modules,
          module not in counted,
          source = source(module, root),
          source != nil,
          defined = module.module_info(:functions),
          :trace.function(session, {module, :_, :_}, true, [:call_count]) > 0,
          {fun, arity} <- defined,
          do: {module, fun, arity, source}

    :persistent_term.put(@key, %{armed | functions: functions ++ more})
  end

  @doc """
  The functions run since `arm_boot/1`, as `measure/3` gives them but with every function
  of a module loaded again since (a test helper's Mimic.copy/1) counted as run, and ends
  counting: a measured job arms it again (`arm_apps/0`). `:incomplete` when counting
  was not armed.
  """
  @spec take_boot() :: [function_ref()] | :incomplete
  def take_boot do
    case :persistent_term.get(@key, nil) do
      nil ->
        :incomplete

      armed ->
        refs = read(armed, :boot)
        disarm()
        refs
    end
  end

  @doc "The modules of `apps` that can be loaded, loaded."
  @spec modules_of([atom()]) :: [module()]
  def modules_of(apps) do
    for app <- apps,
        module <- List.wrap(Application.spec(app, :modules)),
        Code.ensure_loaded?(module),
        do: module
  end

  @doc """
  Turns call counting on for `modules` (those with a source under the root, `root/0`)
  once per VM, and returns the armed state: the session and every function counted.
  """
  @spec arm([module()]) :: %{
          session: term(),
          functions: [{module(), atom(), arity(), String.t()}]
        }
  def arm(modules) do
    case :persistent_term.get(@key, nil) do
      nil -> do_arm(modules)
      armed -> armed
    end
  end

  defp do_arm(modules) do
    session = :trace.session_create(@name, self(), [])
    root = root()

    functions =
      for module <- modules,
          source = source(module, root),
          source != nil,
          :trace.function(session, {module, :_, :_}, true, [:call_count]) > 0,
          {fun, arity} <- module.module_info(:functions),
          do: {module, fun, arity, source}

    armed = %{session: session, functions: functions}
    :persistent_term.put(@key, armed)
    armed
  end

  @doc """
  The source file of `module` relative to `root`, or `nil` when it has none or it is not
  under `root`.
  """
  @spec source(module(), Path.t()) :: String.t() | nil
  def source(module, root) do
    with source when is_list(source) <- module.module_info(:compile)[:source],
         relative = Path.relative_to(List.to_string(source), root),
         :relative <- Path.type(relative) do
      relative
    else
      _outside -> nil
    end
  end

  # A function whose counting is off (its module was loaded again) makes a job's footprint
  # `:incomplete` (`:job`); the start (`:boot`) counts it as run, so a module a test helper
  # compiles again (Mimic.copy/1) rests whole on every function of it.
  defp read(%{session: session, functions: functions}, off) do
    Enum.reduce_while(functions, [], fn {module, fun, arity, source}, acc ->
      case {:trace.info(session, {module, fun, arity}, :call_count), off} do
        {{:call_count, count}, _off} when is_integer(count) and count > 0 ->
          {:cont, [{source, module, fun, arity} | acc]}

        {{:call_count, count}, _off} when is_integer(count) ->
          {:cont, acc}

        {_off, :boot} ->
          {:cont, [{source, module, fun, arity} | acc]}

        {_off, :job} ->
          {:halt, :incomplete}
      end
    end)
    |> case do
      :incomplete -> :incomplete
      refs -> Enum.reverse(refs)
    end
  end

  @doc """
  The directory sources are named from: where the worker started (`arm_boot/1`), else the
  current directory.
  """
  @spec root() :: Path.t()
  def root, do: :persistent_term.get(@root, nil) || File.cwd!()

  @doc "Ends counting and forgets the armed state (for tests)."
  @spec disarm() :: :ok
  def disarm do
    case :persistent_term.get(@key, nil) do
      nil ->
        :ok

      %{session: session} ->
        :trace.session_destroy(session)
        :persistent_term.erase(@key)
        :ok
    end
  end
end
