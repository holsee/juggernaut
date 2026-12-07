defmodule Juggernaut.CLI.InputsTest do
  use Juggernaut.UnitCase, async: false

  alias Juggernaut.CLI.Inputs
  alias Juggernaut.Fixtures
  alias Juggernaut.Store
  alias Juggernaut.Store.Layout
  alias Juggernaut.Store.Runs

  @moduletag :tmp

  defp write(root, path, text) do
    full = Path.join(root, path)
    File.mkdir_p!(Path.dirname(full))
    File.write!(full, text)
  end

  describe "load_run/2" do
    test "\"latest\" is the newest run recorded, as latest~0 names it", %{tmp_dir: root} do
      store = Store.root(root)
      {:ok, :created} = Layout.ensure(store)
      :ok = Runs.write(store, Fixtures.run())
      :ok = Runs.write(store, %{Fixtures.later_run() | id: "20261124T090000Z-0b0b"})
      ctx = %{root: root, env: %{}}

      assert {:ok, latest} = Inputs.load_run(ctx, "latest")
      assert latest.id == hd(Runs.list(store))
      assert {:ok, %{id: id}} = Inputs.load_run(ctx, {:latest, 0})
      assert latest.id == id
      assert {:ok, %{id: "20261123T150102Z-7f3a"}} = Inputs.load_run(ctx, {:latest, 1})
    end

    test "\"latest\" with no run recorded is the usage error of latest~0", %{tmp_dir: root} do
      {:ok, :created} = Layout.ensure(Store.root(root))
      ctx = %{root: root, env: %{}}

      assert {:error, %{type: :usage, message: "no runs recorded yet"}} =
               Inputs.load_run(ctx, "latest")
    end
  end

  describe "view_options/3" do
    test "carries the context's ansi setting, off when it has none", %{tmp_dir: root} do
      write(root, "lib/a.ex", "defmodule A do\nend\n")
      run = Fixtures.run()

      assert {:ok, %{ansi: true}} = Inputs.view_options(%{root: root, env: %{}, ansi: true}, run)
      assert {:ok, %{ansi: false}} = Inputs.view_options(%{root: root, env: %{}}, run)
    end
  end

  test "test_files/2 lists the test files of every path, sorted", %{tmp_dir: root} do
    write(root, "test/z_test.exs", "")
    write(root, "test/a/m_test.exs", "")
    write(root, "spec/b_test.exs", "")
    write(root, "spec/helper.exs", "")

    assert Inputs.test_files(root, ["test", "spec"]) ==
             ["spec/b_test.exs", "test/a/m_test.exs", "test/z_test.exs"]
  end

  test "print/1 drops only the final newlines, not other trailing space" do
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(Mix.Shell.IO) end)

    Inputs.print(["| a |  ", "\n"])
    assert_received {:mix_shell, :info, ["| a |  "]}
  end
end
