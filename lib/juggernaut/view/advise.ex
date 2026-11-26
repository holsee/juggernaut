defmodule Juggernaut.View.Advise do
  @moduledoc """
  `mix juggernaut.advise` for people (`:human`) and for agents (`:agent`, one JSON
  document, `"kind": "advise"`), from `Juggernaut.Advise.analyse/2`, and the result of
  `--verify` (`verified/2`).

  The agent document holds `counts` (mutants by category), `modules`, `startup` (each
  boot-set function with its `advice` and evidence), `tests` (each probed test file:
  `observed` and `declared` category), `misclassified`, `seams`, `declarations` and
  `next`, the commands that would act on the advice. A `declare` advice is a person's to
  act on: its command is listed under `for_a_person`, never under `next`.
  """

  alias Juggernaut.Advise
  alias Juggernaut.View

  @shown 10

  @doc "Renders `advice` in `format`."
  @spec render(:human | :agent, Advise.t()) :: iodata()
  def render(:agent, advice), do: Jason.encode!(agent(advice))
  def render(:human, advice), do: human(advice)

  # Agent ------------------------------------------------------------------------------

  @doc "The agent document of `advice` (keys in a stable order)."
  @spec agent(Advise.t()) :: Jason.OrderedObject.t()
  def agent(advice) do
    object([
      {"format", 1},
      {"kind", "advise"},
      {"run_id", advice.run_id},
      {"lane", Atom.to_string(advice.lane)},
      {"counts", object(Enum.map(Advise.categories(), &{Atom.to_string(&1), advice.counts[&1]}))},
      {"modules", Enum.map(advice.modules, &agent_module/1)},
      {"startup", Enum.map(advice.startup, &agent_startup/1)},
      {"tests", Enum.map(advice.tests, &agent_test/1)},
      {"misclassified", Enum.map(advice.misclassified, &agent_test/1)},
      {"seams", Enum.map(advice.seams, &agent_seam/1)},
      {"declarations", Enum.map(advice.declarations, &agent_declaration/1)},
      {"integration_only", advice.integration_only},
      {"integration",
       object([{"tags", advice.integration.tags}, {"paths", advice.integration.paths}])},
      {"next", next(advice)},
      {"for_a_person", for_a_person(advice)}
    ])
  end

  defp agent_module(m) do
    object([
      {"module", m.module},
      {"file", m.file},
      {"counts", object(Enum.map(Advise.categories(), &{Atom.to_string(&1), m.counts[&1]}))}
    ])
  end

  defp agent_startup(f) do
    e = f.evidence

    object([
      {"function", f.name},
      {"file", f.file},
      {"core", f.core?},
      {"mutants", f.mutants},
      {"warm_settled", f.warm_settled},
      {"advice", Atom.to_string(f.advice)},
      {"declaration", f.declaration && Atom.to_string(f.declaration)},
      {"evidence",
       object([
         {"pairs", e.pairs},
         {"killed", e.killed},
         {"survived", e.survived},
         {"disagreed", Enum.map(e.disagreed, &disagreed/1)},
         {"stale", e.stale},
         {"sources", e.sources}
       ])}
    ])
  end

  defp disagreed(d),
    do:
      object([{"id", d.id}, {"warm", Atom.to_string(d.warm)}, {"fresh", Atom.to_string(d.fresh)}])

  defp agent_test(t) do
    object([
      {"file", t.file},
      {"observed", Atom.to_string(t.observed)},
      {"declared", Atom.to_string(t.declared)},
      {"tags", Enum.map(t.tags, &Atom.to_string/1)},
      {"sites", t.sites},
      {"own", t.own},
      {"file_level", t.file_level},
      {"unowned", t.unowned},
      {"startup_hits", t.startup_hits},
      {"misclassified", t.misclassified}
    ])
  end

  defp agent_seam(s) do
    object([
      {"kind", Atom.to_string(s.kind)},
      {"subject", s.subject},
      {"file", s.file},
      {"mutants", s.mutants},
      {"why", s.why},
      {"suggestion", s.suggestion}
    ])
  end

  defp agent_declaration(d) do
    object([
      {"function", d.name},
      {"state", Atom.to_string(d.state)},
      {"by", d.by},
      {"acked", d.acked},
      {"reason", d.reason},
      {"pairs", d.pairs}
    ])
  end

  defp object(pairs), do: Jason.OrderedObject.new(pairs)

  @doc "The commands an agent may run on `advice`: `--verify` for functions with no evidence."
  @spec next(Advise.t()) :: [String.t()]
  def next(advice) do
    case for(%{advice: :verify} = f <- advice.startup, do: f.name) do
      [] ->
        []

      names ->
        ["mix juggernaut.advise --verify " <> Enum.map_join(names, " ", &("--function " <> &1))]
    end
  end

  @doc """
  The commands only a person may run on `advice`: declaring each function whose evidence
  allows it, and acknowledging each core declaration still unacknowledged.
  """
  @spec for_a_person(Advise.t()) :: [String.t()]
  def for_a_person(advice) do
    declare =
      for %{advice: :declare} = f <- advice.startup,
          do: "mix juggernaut.advise --warm-safe #{f.name} --reason TEXT"

    ack =
      for %{state: :unacked} = d <- advice.declarations,
          do: "mix juggernaut.advise --ack #{d.name} --as NAME"

    declare ++ ack
  end

  # Human ------------------------------------------------------------------------------

  defp human(advice) do
    [
      "Advice on run #{advice.run_id} (#{advice.lane} lane)\n\n",
      counts_line(advice.counts),
      integration_only_line(advice.integration_only),
      section("Modules with the most fallbacks", module_lines(advice.modules)),
      section("Boot set", startup_lines(advice.startup)),
      section("Misclassified tests", misclassified_lines(advice)),
      section("Seams", seam_lines(advice.seams)),
      section("Warm-safe declarations", declaration_lines(advice.declarations)),
      section("Next", next(advice)),
      section("For a person (never an agent)", for_a_person(advice))
    ]
  end

  defp counts_line(counts) do
    "Mutants: " <>
      Enum.map_join(Advise.categories(), ", ", &"#{counts[&1]} #{&1}") <> "\n"
  end

  defp integration_only_line(0), do: []

  defp integration_only_line(n),
    do:
      "Killed only by integration tests: #{n} (they count as killed; no unit test " <>
        "catches them)\n"

  defp section(_title, []), do: []
  defp section(title, lines), do: ["\n", title, "\n", Enum.map(lines, &["  ", &1, "\n"])]

  defp module_lines(modules) do
    modules
    |> Enum.filter(&(&1.counts.startup + &1.counts.integration > 0))
    |> Enum.take(@shown)
    |> Enum.map(fn m ->
      "#{m.module}: #{m.counts.startup} startup, #{m.counts.integration} integration, " <>
        "#{m.counts.unit} unit"
    end)
  end

  defp startup_lines(startup) do
    Enum.map(startup, fn f ->
      e = f.evidence

      "#{f.name}#{if f.core?, do: " (core)", else: ""}: #{View.count(f.mutants, "mutant", "mutants")}, " <>
        "#{e.pairs} warm/fresh #{if e.pairs == 1, do: "pair", else: "pairs"} " <>
        "(#{length(e.disagreed)} disagreed): #{advice_text(f.advice)}"
    end)
  end

  defp advice_text(:declared), do: "declared warm-safe, settled on a warm worker"
  defp advice_text(:unsafe), do: "warm and fresh disagree; keep booting it fresh"
  defp advice_text(:declare), do: "every pair agreed; a person may declare it warm-safe"
  defp advice_text(:verify), do: "no evidence at this code; run --verify"
  defp advice_text(:boot_only), do: "no test runs it after boot; it always needs a fresh boot"

  defp misclassified_lines(advice) do
    Enum.map(advice.misclassified, fn t ->
      "#{t.file} (declared #{t.declared}, behaves as #{t.observed}): #{t.misclassified}"
    end)
  end

  defp seam_lines(seams) do
    seams
    |> Enum.take(@shown)
    |> Enum.map(fn s -> "#{s.subject} (#{s.kind}): #{s.why}. Seam: #{s.suggestion}" end)
  end

  defp declaration_lines(declarations) do
    Enum.map(declarations, fn d ->
      ack = if d.acked, do: ", acked", else: ""
      "#{d.name}: #{d.state} (by #{d.by || "unknown"}#{ack}): #{d.reason}"
    end)
  end

  @doc "The human or agent output of `--verify`: each function's pairs and their agreement."
  @spec verified(:human | :agent, [map()]) :: iodata()
  def verified(:agent, functions) do
    Jason.encode!(
      object([
        {"format", 1},
        {"kind", "advise_verify"},
        {"functions",
         Enum.map(functions, fn e ->
           object([
             {"function", Juggernaut.WarmSafe.name(e.function)},
             {"pairs", e.pairs},
             {"agreed", e.killed + e.survived},
             {"disagreed", Enum.map(e.disagreed, &disagreed/1)},
             {"allows", e.allows?}
           ])
         end)}
      ])
    )
  end

  def verified(:human, functions) do
    Enum.map_join(functions, "\n", fn e ->
      verdict = if e.allows?, do: "all agreed", else: "#{length(e.disagreed)} disagreed"
      "#{Juggernaut.WarmSafe.name(e.function)}: #{e.pairs} warm/fresh pairs, #{verdict}"
    end)
  end
end
