defmodule Juggernaut.Cache.DocsTest do
  @moduledoc """
  The documents a source names (review C-4): what makes a named document an input of the
  cached results resting on that source only.
  """
  use Juggernaut.UnitCase, async: true

  @moduletag :tmp

  alias Juggernaut.Cache.Docs

  test "doc?/1: the Markdown files at the root, and everything under docs/ and .github/" do
    for doc <- ["INTRO.md", "STANDARDS.md", "docs", "docs/guide.md", "docs/a.png", ".github"],
        do: assert(Docs.doc?(doc), doc)

    for other <- ["lib/a.md", "guides/x.md", "README.txt", "docsite/a.md", ".githubx/a"],
        do: refute(Docs.doc?(other), other)
  end

  test "by_source/3 gives each source the documents it names as a path string", %{tmp_dir: dir} do
    files = %{
      "test/a_test.exs" => ~s|File.read!("STANDARDS.md")\nFile.read!("../docs/guide.md")|,
      "test/b_test.exs" => ~s|# see STANDARDS.md\nPath.join("docs", "guide.md")|,
      "lib/c.ex" => ~s|@a "STANDARDS.md"\n@b "STANDARDS.md"\n@c "OTHER.md"|,
      "lib/d.ex" => ~s|"NOT_STANDARDS.md"|,
      # Named out of order: each source's documents are sorted.
      "lib/e.ex" => ~s|"docs/guide.md"\n"STANDARDS.md"|
    }

    for {file, text} <- files do
      File.mkdir_p!(Path.dirname(Path.join(dir, file)))
      File.write!(Path.join(dir, file), text)
    end

    docs = ["STANDARDS.md", "docs/guide.md"]
    sources = Map.keys(files) ++ ["lib/gone.ex", "lib/c.ex"]

    assert Docs.by_source(dir, docs, sources) == %{
             "test/a_test.exs" => ["STANDARDS.md", "docs/guide.md"],
             "lib/c.ex" => ["STANDARDS.md"],
             "lib/e.ex" => ["STANDARDS.md", "docs/guide.md"]
           }

    assert Docs.by_source(dir, [], sources) == %{}
    assert Docs.named(dir, docs, sources) == ["STANDARDS.md", "docs/guide.md"]
    assert Docs.named(dir, docs, ["lib/c.ex", "test/b_test.exs"]) == ["STANDARDS.md"]
  end
end
