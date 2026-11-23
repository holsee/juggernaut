defmodule Mix.Tasks.Juggernaut.Triage do
  @shortdoc "Records, revokes, acknowledges or lists equivalent-mutant claims"

  use Mix.Task

  alias Juggernaut.CLI
  alias Juggernaut.Error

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

  A claim records the function's AST hash and lapses when the function changes. A claim on
  core code changes nothing until a human acknowledges it with `--ack`; agents must never
  acknowledge.

  ## Options

  #{Juggernaut.CLI.Options.docs(@cli)}

  ## Exit codes

    * 0 - recorded or listed
    * 2 - unknown id, missing reason, or another usage error
  """

  @impl Mix.Task
  def run(argv), do: CLI.main(__MODULE__, argv)

  @impl Juggernaut.CLI.Task
  def cli, do: @cli

  @impl Juggernaut.CLI.Task
  def execute(opts, args, _ctx) do
    with {:ok, _action} <- action(opts, args) do
      CLI.unavailable(__MODULE__, "E7")
    end
  end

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
