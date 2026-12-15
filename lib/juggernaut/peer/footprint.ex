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

  alias Juggernaut.Peer.Boot

  @key {__MODULE__, :armed}
  @name :juggernaut_footprint
  @root {__MODULE__, :root}

  @type function_ref :: {String.t(), module(), atom(), arity()}

  @doc """
  Runs `fun` and returns `{its result, the footprint}` when `measure?`, else
  `{its result, nil}`. The footprint is a list of `{source, module, fun, arity}` (sources
  relative to the current directory) or `:incomplete`. `apps` are the project's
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
  from here on. Returns `:ok`.
  """
  @spec arm_boot([atom()]) :: :ok
  def arm_boot(apps) do
    # The sandbox, where the worker starts: a test may leave the working directory elsewhere.
    :persistent_term.put(@root, File.cwd!())
    %{session: session} = apps |> modules_of() |> arm()
    # Arming calls each module's `module_info/1`: none of that ran as the app started.
    :trace.function(session, {:_, :_, :_}, :restart, [:call_count])
    :ok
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

  @doc "The loaded modules of `apps` whose source is under the current directory."
  @spec modules_of([atom()]) :: [module()]
  def modules_of(apps) do
    for app <- apps,
        module <- List.wrap(Application.spec(app, :modules)),
        Code.ensure_loaded?(module),
        do: module
  end

  @doc """
  Turns call counting on for `modules` (those with a source under the current directory)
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
