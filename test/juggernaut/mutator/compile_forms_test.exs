defmodule Juggernaut.Mutator.CompileFormsTest do
  @moduledoc """
  Every mutant of `test/fixtures/compile/forms.ex` compiles (HOL-382): one of each
  `for`, `with`, `receive` and `try` form, and the conditions that bind, whose options,
  clauses or bindings a mutant could break. A mutant that does not compile is a mutator
  bug: the build drops it as an invalid mutant.
  """

  # Compiling switches the compiler's module-conflict option, which is global.
  use Juggernaut.UnitCase, async: false

  import Juggernaut.MutatorHelpers

  @forms Path.expand("../../fixtures/compile/forms.ex", __DIR__)

  # Left out of Juggernaut's own mutation workers (test_helper.exs says why).
  @tag :compile_corpus
  test "the forms compile, and so does each of their mutants" do
    source = File.read!(@forms)
    assert compile(source) == :ok
    assert length(mutate(source).mutants) > 250

    failures =
      for {m, errors} <- compile_failures(source),
          do:
            "#{Juggernaut.Mutant.line(m)} #{m.operator}: #{m.original} -> #{m.replacement}: " <>
              Enum.join(errors, "; ")

    assert failures == []
  end
end
