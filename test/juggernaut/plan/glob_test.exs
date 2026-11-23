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
end
