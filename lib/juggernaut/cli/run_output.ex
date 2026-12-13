defmodule Juggernaut.CLI.RunOutput do
  @moduledoc """
  What `mix juggernaut` writes while a run goes and when it ends (design notes §5): a pure
  reducer over the engine's run events (`t:Juggernaut.View.Stream.event/0`).

    * `--stream`: every event becomes its NDJSON lines on stdout
      (`Juggernaut.View.Stream`); with `--format agent` the last line holds the agent
      document (event `report`). Nothing else goes to stdout.
    * `human`: the live view (`Juggernaut.View.Live`): progress on stderr, each survivor
      as it is found and the summary on stdout.
    * `agent`, `json`, `markdown`, `github`: the live view's stderr lines only; the
      format's document is written once, at the end (`document/2`), so stdout holds that
      document alone.

  `handle/3` returns the writes, in order, as `{:stdout | :stderr, iodata}`.
  """

  alias Juggernaut.Run
  alias Juggernaut.View
  alias Juggernaut.View.Live
  alias Juggernaut.View.Stream

  @formats [:human, :agent, :json, :markdown, :github]

  defstruct [:format, :live, :opts, stream?: false, run_id: nil]

  @type format :: :human | :agent | :json | :markdown | :github
  @type t :: %__MODULE__{
          format: format(),
          stream?: boolean(),
          live: Live.t(),
          opts: View.options(),
          run_id: String.t() | nil
        }
  @type write :: {:stdout | :stderr, iodata()}

  @doc """
  An output for `format`. Options: `stream` (NDJSON, default false), `tty` (redraw the
  progress line; never with `stream`) and the view options of `Juggernaut.View`.
  """
  @spec new(format(), keyword()) :: t()
  def new(format, opts \\ []) when format in @formats do
    {stream?, opts} = Keyword.pop(opts, :stream, false)
    {tty?, opts} = Keyword.pop(opts, :tty, false)
    opts = Keyword.put(opts, :report, stream? and format == :agent)
    view_opts = View.options!(opts)

    %__MODULE__{
      format: format,
      stream?: stream?,
      opts: view_opts,
      live: Live.new([tty: tty? and not stream?] ++ Map.to_list(view_opts))
    }
  end

  @doc "Replaces view options (for example the sources, once the plan names the files)."
  @spec put_options(t(), keyword()) :: t()
  def put_options(%__MODULE__{} = output, opts) do
    view_opts = View.options!(Keyword.merge(Map.to_list(output.opts), opts))
    %{output | opts: view_opts, live: %{output.live | opts: view_opts}}
  end

  @doc "Takes one event at `t_ms` (milliseconds since the run started)."
  @spec handle(t(), Stream.event(), non_neg_integer()) :: {[write()], t()}
  def handle(%__MODULE__{} = output, event, t_ms) do
    output = track(output, event)

    if output.stream? do
      lines = {:stdout, Stream.lines(event, output.run_id, t_ms, output.opts)}
      {[lines | stream_stderr(event)], output}
    else
      {writes, live} = Live.handle(output.live, event, t_ms)
      {keep(writes, output.format), %{output | live: live}}
    end
  end

  # The stream is the whole of stdout; a run that ends with harness errors, unproven or
  # invalid mutants still says so on stderr, as in every other format.
  defp stream_stderr({:run_finished, %Run{} = run}),
    do: Live.harness_errors(run) ++ Live.unproven(run) ++ Live.invalid(run)

  defp stream_stderr(_event), do: []

  defp track(output, {:run_started, %Run{id: id}}), do: %{output | run_id: id}
  defp track(output, _event), do: output

  defp keep(writes, :human), do: writes
  defp keep(writes, _machine), do: Enum.filter(writes, &match?({:stderr, _}, &1))

  @doc """
  What to write to stdout once the run has finished: nothing for `human` and for
  `--stream` (both already wrote it), else the format's document.
  """
  @spec final(t(), Run.t()) :: iodata()
  def final(%__MODULE__{stream?: true}, _run), do: []
  def final(%__MODULE__{format: :human}, _run), do: []
  def final(%__MODULE__{} = output, run), do: document(output, run)

  @doc "The whole document of `run` in the output's format (for `--output PATH`)."
  @spec document(t(), Run.t()) :: iodata()
  def document(%__MODULE__{} = output, %Run{} = run),
    do: View.render(output.format, run, %{output.opts | ansi: false})
end
