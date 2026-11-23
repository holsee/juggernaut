defmodule Juggernaut.Plan.HunksTest do
  use ExUnit.Case, async: true

  alias Juggernaut.Plan.Hunks

  @diff """
  diff --git a/lib/a.ex b/lib/a.ex
  index 1111111..2222222 100644
  --- a/lib/a.ex
  +++ b/lib/a.ex
  @@ -3 +3 @@ defmodule A do
  -  def f, do: 1
  +  def f, do: 2
  @@ -10,2 +10,3 @@ defmodule A do
  -x
  -y
  +x
  +y
  +z
  @@ -20,4 +21,0 @@ defmodule A do
  -gone
  diff --git a/lib/b.ex b/lib/b.ex
  deleted file mode 100644
  --- a/lib/b.ex
  +++ /dev/null
  @@ -1,3 +0,0 @@
  -x
  diff --git a/lib/c.ex b/lib/c.ex
  new file mode 100644
  --- /dev/null
  +++ b/lib/c.ex
  @@ -0,0 +1,2 @@
  +a
  +b
  """

  test "parse/1 collects the new-side lines of each hunk per file" do
    assert Hunks.parse(@diff) == %{
             "lib/a.ex" => MapSet.new([3, 10, 11, 12, 21, 22]),
             "lib/c.ex" => MapSet.new([1, 2])
           }
  end

  test "a deletion-only hunk touches the lines on both sides; a deleted file has none" do
    lines = Hunks.parse(@diff)["lib/a.ex"]
    assert MapSet.subset?(MapSet.new([21, 22]), lines)
    refute Map.has_key?(Hunks.parse(@diff), "lib/b.ex")
  end

  test "a quoted name is unquoted, a name with a space loses git's tab" do
    diff = """
    diff --git "a/lib/caf\\303\\251.ex" "b/lib/caf\\303\\251.ex"
    --- "a/lib/caf\\303\\251.ex"
    +++ "b/lib/caf\\303\\251.ex"
    @@ -2 +2 @@
    -x
    +y
    diff --git a/lib/my file.ex b/lib/my file.ex
    --- a/lib/my file.ex\t
    +++ b/lib/my file.ex\t
    @@ -4 +4 @@
    -x
    +y
    diff --git "a/lib/q\\"t.ex" "b/lib/q\\"t.ex"
    +++ "b/lib/q\\"t.ex"
    @@ -1 +1 @@
    """

    assert Hunks.parse(diff) == %{
             "lib/café.ex" => MapSet.new([2]),
             "lib/my file.ex" => MapSet.new([4]),
             ~s(lib/q"t.ex) => MapSet.new([1])
           }
  end

  test "an added line that reads like a header is content, and other prefixes name no file" do
    diff = """
    diff --git a/lib/a.ex b/lib/a.ex
    +++ b/lib/a.ex
    @@ -1,0 +2,2 @@
    +++ b/lib/fake.ex
    +@@ -1 +9 @@
    diff --git w/lib/b.ex i/lib/b.ex
    +++ i/lib/b.ex
    @@ -1 +1 @@
    """

    assert Hunks.parse(diff) == %{"lib/a.ex" => MapSet.new([2, 3])}
  end

  test "parse/1 of an empty diff is empty" do
    assert Hunks.parse("") == %{}
  end

  test "touched?/2" do
    lines = MapSet.new([3, 10])
    assert Hunks.touched?(1..3, lines)
    assert Hunks.touched?(10..10, lines)
    refute Hunks.touched?(4..9, lines)
  end
end
