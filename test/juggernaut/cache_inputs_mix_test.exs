defmodule Juggernaut.CacheInputsMixTest do
  @moduledoc """
  `Juggernaut.cache_inputs/1` for the current Mix project (review C-5): called as the
  guide documents it, `%{root:, config:}`, it lists the project's path dependencies as a
  run keys them. Each call runs in a VM of its own, where the project is the only one on
  Mix's stack.
  """
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.FixtureProject

  @tag :tmp
  test "lists the current Mix project's path dependencies by default, and only its own",
       %{tmp_dir: dir} do
    root = Path.join(dir, "p")

    for {file, text} <- [
          {"p/mix.exs",
           mix("P", :p, ~s([{:inside, path: "inside"}, {:outside, path: "../outside"}]))},
          {"p/lib/p.ex", "defmodule P do\nend\n"},
          {"p/inside/mix.exs", mix("Inside", :inside, "[]")},
          {"p/inside/lib/i.ex", "defmodule I do\nend\n"},
          {"outside/mix.exs", mix("Outside", :outside, "[]")}
        ] do
      path = Path.join(dir, file)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, text)
    end

    FixtureProject.commit!(root)

    # A fresh VM: `Mix.Project.in_project/3` here would stack the project on Juggernaut's
    # own, and Mix would read its deps as those of a dependency.
    inputs = fn request ->
      out = Path.join(dir, "inputs.bin")

      script = """
      Mix.start()
      :ok = Application.load(:juggernaut)
      Mix.Project.in_project(:p, #{inspect(root)}, fn _module ->
        {:ok, config} = Juggernaut.Config.load(#{inspect(root)}, %{})
        request = Map.put(#{request}, :config, config)
        File.write!(#{inspect(out)}, :erlang.term_to_binary(Juggernaut.cache_inputs(request)))
      end)
      """

      ebins = Path.wildcard(Path.join(Mix.Project.build_path(), "lib/*/ebin"))
      args = Enum.flat_map(ebins, &["-pa", &1]) ++ ["-e", script]
      {_out, 0} = System.cmd("elixir", args, stderr_to_stdout: true, env: [{"MIX_ENV", "test"}])
      out |> File.read!() |> :erlang.binary_to_term()
    end

    current = inputs.(~s(%{root: #{inspect(root)}}))
    assert current.unkeyed == ["../outside"]
    assert "inside/lib/i.ex" in current.files

    # Asked about another directory than the current project's, none is listed.
    assert inputs.(~s(%{root: #{inspect(Path.join(root, "inside"))}})).unkeyed == []

    # A caller's own list is taken as it is.
    assert inputs.(~s(%{root: #{inspect(root)}, path_deps: []})).unkeyed == []
  end

  defp mix(name, app, deps),
    do: """
    defmodule #{name}.MixProject do
      use Mix.Project
      def project, do: [app: #{inspect(app)}, version: "0.1.0", deps: #{deps}]
    end
    """
end
