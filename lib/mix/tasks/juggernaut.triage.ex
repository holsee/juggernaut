defmodule Mix.Tasks.Juggernaut.Triage do
  @shortdoc "Records, revokes, acknowledges or lists equivalent-mutant claims"

  use Mix.Task

  alias Juggernaut.CLI
  alias Juggernaut.Config
  alias Juggernaut.Error
  alias Juggernaut.MutantId
  alias Juggernaut.Plan
  alias Juggernaut.Store
  alias Juggernaut.Store.Runs
  alias Juggernaut.Triage

  @behaviour Juggernaut.CLI.Task

  @cli [
    options: [
      equivalent: [type: :boolean, doc: "Claim the mutant ID is equivalent (needs --reason)."],
      reason: [type: :string, value: "TEXT", doc: "Why the claim holds."],
      revoke: [type: :string, value: "ID", doc: "Remove the claim on ID."],
      ack: [type: :string, value: "ID", doc: "Acknowledge a core claim as a human (needs --as)."],
      as: [type: :string, value: "NAME", doc: "Who acknowledges."],
      list: [type: :boolean, doc: "List the claims and whether each still applies."]
    ],
    positional: {0, 1}
  ]

  @moduledoc """
  Manages the committed triage file, `.juggernaut.triage.json`.

      mix juggernaut.triage ID --equivalent --reason TEXT
      mix juggernaut.triage --revoke ID
      mix juggernaut.triage --ack ID --as NAME
      mix juggernaut.triage --list

  A claim names a mutant of the latest scored run, says why it is equivalent (no test
  can tell it from the original), records who made it (`JUGGERNAUT_ACTOR`) and the hash
  of the mutated function, and lapses when that function changes. A claim that applies
  makes the mutant `equivalent`: not run and not scored. A claim on core code changes
  nothing until a human acknowledges it with `--ack`; agents must never acknowledge, and
  an `--as` name or `JUGGERNAUT_ACTOR` starting with `agent` is refused.

  `--list` shows each claim with its state now: `applies`, `unacked` (core, waiting for
  a human), `lapsed` (its function changed, or its file does not parse) or `unmatched` (no
  mutant has its key any more, or the config leaves it out, so a run has nothing to apply it
  to: claim the mutant again if it has a new id, and revoke this claim if it will not come
  back). A run of the whole code base warns of unmatched claims too.

  ## Options

  #{Juggernaut.CLI.Options.docs(@cli)}

  ## Exit codes

    * 0 - recorded or listed
    * 2 - unknown id, missing reason, an agent acknowledging, a malformed triage file or
      config, or
      another usage error
  """

  @impl Mix.Task
  def run(argv), do: CLI.main(__MODULE__, argv)

  @impl Juggernaut.CLI.Task
  def cli, do: @cli

  @impl Juggernaut.CLI.Task
  def execute(opts, args, ctx) do
    with {:ok, action} <- action(opts, args),
         {:ok, triage} <- Triage.read(ctx.root) do
      perform(action, triage, ctx)
    end
  end

  defp perform({:equivalent, id, reason}, triage, ctx), do: claim(id, reason, triage, ctx)
  defp perform({:revoke, id}, triage, ctx), do: revoke(id, triage, ctx)
  defp perform({:ack, id, name}, triage, ctx), do: ack(id, name, triage, ctx)
  defp perform(:list, triage, ctx), do: list(triage, ctx)

  defp claim(id, reason, triage, ctx) do
    with {:ok, run} <- latest_run(ctx.root),
         {:ok, mutant} <- find(run.mutants, id),
         {:ok, hash} <- current_hash(ctx.root, mutant),
         triage = Triage.claim(triage, mutant, hash, reason, actor(ctx.env), now()),
         :ok <- Triage.write(ctx.root, triage) do
      info("claimed #{mutant.id} equivalent: #{reason}")
      if mutant.core?, do: info(ack_hint(mutant))
      :ok
    end
  end

  defp revoke(id, triage, ctx) do
    with {:ok, entry} <- Triage.find(triage, id),
         :ok <- Triage.write(ctx.root, Triage.revoke(triage, entry["key"])) do
      info("revoked the claim on #{entry["id"]}")
    end
  end

  defp ack(id, name, triage, ctx) do
    with :ok <- human(name, ctx.env),
         {:ok, entry} <- Triage.find(triage, id),
         :ok <- Triage.write(ctx.root, Triage.ack(triage, entry["key"], name, now())) do
      info("acknowledged the claim on #{entry["id"]} as #{name}")
    end
  end

  defp list(triage, ctx) do
    with {:ok, unmatched} <- unmatched(triage, ctx) do
      case listing(triage, ctx.root, unmatched) do
        [] -> info("no triage claims")
        lines -> Enum.each(lines, &info/1)
      end
    end
  end

  # The claims no mutant of their files has the key of.
  defp unmatched(%Triage{entries: []}, _ctx), do: {:ok, []}

  defp unmatched(%Triage{entries: entries} = triage, ctx) do
    with {:ok, config} <- Config.load(ctx.root, ctx.env) do
      {:ok, Triage.unmatched(triage, Plan.mutants_in(config, Enum.map(entries, & &1["file"])))}
    end
  end

  defp ack_hint(mutant) do
    "core code: the claim changes nothing until a human runs " <>
      "mix juggernaut.triage --ack #{MutantId.hash_part(mutant.id)} --as NAME"
  end

  @doc """
  One line per claim of `triage`: its id, its state against the project at `root` now
  (`Juggernaut.Triage.state/3`, or `unmatched` for one of `unmatched` that has not lapsed),
  its reason, who claimed it and who acknowledged it.
  """
  @spec listing(Triage.t(), Path.t(), [Triage.entry()]) :: [String.t()]
  def listing(%Triage{entries: entries}, root, unmatched) do
    {lines, _cache} =
      Enum.map_reduce(entries, %{}, fn entry, cache ->
        {hash, cache} = Triage.key_hash(root, entry["file"], entry["key"], cache)
        state = Triage.state(entry, hash, false)
        gone? = state != :lapsed and entry in unmatched
        {line(entry, if(gone?, do: :unmatched, else: state)), cache}
      end)

    lines
  end

  defp line(entry, state),
    do:
      "#{entry["id"]}  #{state}  #{entry["reason"]}  " <>
        "(by #{entry["by"] || "unknown"}#{acked(entry)})"

  defp acked(%{"ack" => %{"by" => by}}), do: ", acked by #{by}"
  defp acked(_entry), do: ""

  defp latest_run(root) do
    case Runs.load_scored(Store.root(root)) do
      {:ok, run} -> {:ok, run}
      {:error, _none} -> usage("there is no recorded run to triage; run mix juggernaut first")
    end
  end

  defp find(mutants, id) do
    case MutantId.find(mutants, id) do
      {:ok, mutant} ->
        {:ok, mutant}

      {:error, :unknown} ->
        usage("unknown mutant id #{inspect(id)}")

      {:error, {:ambiguous, ids}} ->
        usage("ambiguous mutant id #{inspect(id)}: #{Enum.join(ids, ", ")}")
    end
  end

  defp current_hash(root, mutant) do
    case Triage.function_hash(root, mutant) do
      {nil, _cache} -> usage("cannot read #{mutant.file}")
      {hash, _cache} -> {:ok, hash}
    end
  end

  @doc "Who makes a claim: `JUGGERNAUT_ACTOR`, trimmed, or `nil` when unset or blank."
  @spec actor(map()) :: String.t() | nil
  def actor(env) do
    case env |> Map.get("JUGGERNAUT_ACTOR", "") |> String.trim() do
      "" -> nil
      actor -> actor
    end
  end

  @doc """
  `:ok` unless `name`, or `JUGGERNAUT_ACTOR` in `env`, names an agent (starts with
  `agent`): an acknowledgement is a human's.
  """
  @spec human(String.t(), map()) :: :ok | {:error, Error.t()}
  def human(name, env) do
    if Enum.any?([name, actor(env)], &agent?/1),
      do: usage("an acknowledgement is a human's; an agent never acknowledges a claim"),
      else: :ok
  end

  defp agent?(nil), do: false

  defp agent?(name),
    do: name |> String.trim() |> String.downcase() |> String.starts_with?("agent")

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()

  defp info(line), do: Mix.shell().info(line)

  @doc """
  The one action asked for: `{:equivalent, id, reason}`, `{:revoke, id}`,
  `{:ack, id, name}` or `:list`.
  """
  @spec action(keyword(), [String.t()]) :: {:ok, term()} | {:error, Error.t()}
  def action(opts, args) do
    case requested(opts, args) do
      [one] -> validate(one)
      [] -> usage("nothing to do: give ID --equivalent, --revoke ID, --ack ID or --list")
      _many -> usage("give only one of ID --equivalent, --revoke ID, --ack ID or --list")
    end
  end

  defp requested(opts, args) do
    claim = if args != [] or opts[:equivalent], do: {:equivalent, List.first(args), opts}
    revoke = if opts[:revoke], do: {:revoke, opts[:revoke]}
    ack = if opts[:ack], do: {:ack, opts[:ack], opts[:as]}
    list = if opts[:list], do: :list
    Enum.reject([claim, revoke, ack, list], &is_nil/1)
  end

  defp validate({:equivalent, nil, _opts}), do: usage("--equivalent needs a mutant ID")

  defp validate({:equivalent, id, opts}) do
    reason = String.trim(opts[:reason] || "")

    cond do
      opts[:equivalent] != true -> usage("say what the claim is: ID --equivalent --reason TEXT")
      reason == "" -> usage("--reason is required and must not be empty")
      true -> {:ok, {:equivalent, id, reason}}
    end
  end

  defp validate({:ack, _id, nil}), do: usage("--ack needs --as NAME")
  defp validate(action), do: {:ok, action}

  defp usage(message), do: {:error, Error.usage(message)}
end
