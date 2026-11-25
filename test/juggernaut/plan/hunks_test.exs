defmodule Juggernaut.Plan.HunksTest do
  use Juggernaut.UnitCase, async: true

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

  test "a diff without a leading diff line still reads its first header" do
    assert Hunks.parse("+++ b/lib/a.ex\n@@ -1 +4 @@\n") == %{"lib/a.ex" => MapSet.new([4])}
  end

  test "a file's header is read once: a second +++ before its first hunk is no header" do
    diff = "diff --git a/lib/a.ex b/lib/a.ex\n+++ b/lib/a.ex\n+++ b/lib/z.ex\n@@ -1 +4 @@\n"
    assert Hunks.parse(diff) == %{"lib/a.ex" => MapSet.new([4])}
    # A deleted file's header is read too.
    assert Hunks.parse("+++ /dev/null\n+++ b/lib/z.ex\n@@ -1 +4 @@\n") == %{}
  end

  test "headers whose new side is not digits, or that do not close, add nothing" do
    for header <- [
          "@@ -1 +2 junk",
          "@@ -1 + @@",
          "@@ -1 +5, @@",
          "@@ -1 +x @@",
          "@@ -1 +5,x @@",
          "@@ -1 +5,1,2 @@",
          "@@ -1 -2 @@",
          "@@ -1"
        ] do
      diff = "diff --git a/lib/a.ex b/lib/a.ex\n+++ b/lib/a.ex\n#{header}\n"
      assert Hunks.parse(diff) == %{"lib/a.ex" => MapSet.new()}, header
    end

    diff = "diff --git a/lib/a.ex b/lib/a.ex\n+++ b/lib/a.ex\n@@ -10,25 +30,12 @@\n"
    assert Hunks.parse(diff) == %{"lib/a.ex" => MapSet.new(30..41)}
  end

  test "a file in two sections keeps the lines of both" do
    section = fn line ->
      "diff --git a/lib/a.ex b/lib/a.ex\n+++ b/lib/a.ex\n@@ -1 +#{line} @@\n"
    end

    assert Hunks.parse(section.(2) <> section.(9)) == %{"lib/a.ex" => MapSet.new([2, 9])}
  end

  test "only git's tab is trimmed from a name, so a name ending in a space keeps it" do
    diff = "diff --git a/lib/a  b/lib/a \n+++ b/lib/a \t\n@@ -1 +1 @@\n"
    assert Hunks.parse(diff) == %{"lib/a " => MapSet.new([1])}
  end

  test "octal escapes are three digits, the first 0-3; anything else is taken as written" do
    names = %{
      ~S(\101) => "A",
      ~S(\011) => "\t",
      ~S(\100) => "@",
      ~S(\070) => "8",
      ~S(\377) => <<255>>,
      ~S(\477) => "477",
      ~S(\181) => "181",
      ~S(\118) => "118",
      ~S(\/11) => "/11",
      ~S(\1/1) => "1/1",
      ~S(\11/) => "11/",
      ~S(\!11) => "!11",
      ~S(\1!1) => "1!1",
      ~S(\11!) => "11!",
      ~S(\n\t\q) => "\n\tq"
    }

    for {escaped, name} <- names do
      diff = "+++ \"b/lib/#{escaped}.ex\"\n@@ -1 +1 @@\n"
      assert Hunks.parse(diff) == %{"lib/#{name}.ex" => MapSet.new([1])}, escaped
    end
  end

  test "a quoted name that never closes ends with the line" do
    assert Hunks.parse(~s(+++ "b/lib/open.ex\n@@ -1 +3 @@\n)) == %{
             "lib/open.ex" => MapSet.new([3])
           }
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
