defmodule Juggernaut.Plan.GlobTest do
  use ExUnit.Case, async: true

  alias Juggernaut.Plan.Glob

  test "a plain path matches itself and, as a directory, what is under it" do
    assert Glob.match?("lib/a.ex", "lib/a.ex")
    assert Glob.match?("lib", "lib/a/b.ex")
    assert Glob.match?("lib/", "lib/a.ex")
    refute Glob.match?("lib", "library/a.ex")
    refute Glob.match?("lib/a.ex", "lib/a.exs")
  end

  test "* and ? stay within a segment, ** crosses them" do
    assert Glob.match?("lib/*.ex", "lib/a.ex")
    refute Glob.match?("lib/*.ex", "lib/a/b.ex")
    assert Glob.match?("lib/**/*.ex", "lib/a.ex")
    assert Glob.match?("lib/**/*.ex", "lib/a/b/c.ex")
    assert Glob.match?("lib/core/**", "lib/core/x/y.ex")
    assert Glob.match?("lib/?.ex", "lib/a.ex")
    refute Glob.match?("lib/?.ex", "lib/ab.ex")
  end

  test "{a,b} alternates; other characters are literal" do
    assert Glob.match?("lib/{a,b}.ex", "lib/b.ex")
    refute Glob.match?("lib/{a,b}.ex", "lib/c.ex")
    assert Glob.match?("lib/a,b.ex", "lib/a,b.ex")
    refute Glob.match?("lib/a.ex", "lib/aXex")
  end

  @tag tmp_dir: Juggernaut.TestPaths.tmp_dir_tag()
  test "[...] classes match as Path.wildcard/1 matches them", %{tmp_dir: dir} do
    names = ~w(a b c , - x z ab) |> Enum.map(&"#{&1}.ex")
    for name <- names, do: File.write!(Path.join(dir, name), "")

    for glob <-
          ~w([ab].ex [a,b].ex [a-c].ex [a-a].ex [z-a].ex [c-a-x].ex [,].ex [a-].ex [-x].ex [!a].ex [ab.ex) do
      expected = dir |> Path.join(glob) |> Path.wildcard() |> Enum.map(&Path.basename/1)
      matched = Enum.filter(names, &Glob.match?(glob, &1))
      assert Enum.sort(matched) == Enum.sort(expected), glob
    end

    assert Glob.match?("lib/[ab].ex", "lib/a.ex")
    refute Glob.match?("lib/[ab].ex", "lib/c.ex")
  end
end
