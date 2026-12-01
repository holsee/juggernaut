defmodule Juggernaut.Engine.RequestTest do
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Config
  alias Juggernaut.Engine.Request
  alias Juggernaut.Error

  @moduletag :tmp
  @scope %{kind: :full, ref: nil, files: [], core: false}

  setup %{tmp_dir: dir} do
    File.mkdir_p!(Path.join(dir, "lib"))
    {:ok, config} = Config.load(dir, %{})
    %{config: config}
  end

  defp request(c, extra \\ %{}) do
    Map.merge(%{root: "/p", config: c.config, lane: :gate, scope: @scope}, extra)
  end

  test "a complete request passes, without its nil values", c do
    assert {:ok, valid} = Request.validate(request(c, %{seed: nil, workers: 2}), :run)
    assert valid == request(c, %{workers: 2})
  end

  test "size_ok is a boolean of a run; a check takes none", c do
    assert {:ok, %{size_ok: true}} = Request.validate(request(c, %{size_ok: true}), :run)
    assert {:error, %Error{type: :usage}} = Request.validate(request(c, %{size_ok: 1}), :run)

    check = c |> request(%{size_ok: true, ids: ["a"]}) |> Map.drop([:lane, :scope])
    assert {:error, %Error{type: :usage, message: message}} = Request.validate(check, :check)
    assert message =~ "size_ok"
  end

  test "a missing required key is a usage error naming it", c do
    assert {:error, %Error{type: :usage, message: message}} =
             Request.validate(Map.delete(request(c), :lane), :run)

    assert message =~ "required :lane option not found"
  end

  test "a required key given as nil counts as missing", c do
    assert {:error, %Error{type: :usage, message: message}} =
             Request.validate(request(c, %{root: nil}), :run)

    assert message =~ ":root"
  end

  test "an unknown key is a usage error naming it", c do
    assert {:error, %Error{type: :usage, message: message}} =
             Request.validate(request(c, %{max_mutant: 3}), :run)

    assert message =~ "unknown options [:max_mutant]"
  end

  test "a mistyped value is a usage error", c do
    assert {:error, %Error{type: :usage, message: message}} =
             Request.validate(request(c, %{lane: :fast}), :run)

    assert message =~ ":lane"

    assert {:error, %Error{type: :usage, message: scope_message}} =
             Request.validate(request(c, %{scope: %{kind: :everything}}), :run)

    assert scope_message =~ ":kind in [:changed, :since, :files, :full]"
  end

  test "a scope with only its kind gets ref nil, no files and no core", c do
    assert {:ok, %{scope: %{kind: :full, ref: nil, files: [], core: false}}} =
             Request.validate(request(c, %{scope: %{kind: :full}}), :run)

    assert {:ok, %{scope: %{kind: :since, ref: "main", files: []}}} =
             Request.validate(request(c, %{scope: %{kind: :since, ref: "main"}}), :run)
  end

  test "a scope's ref must be a string or nil and its files a list of strings", c do
    assert {:error, %Error{type: :usage, message: core_message}} =
             Request.validate(request(c, %{scope: %{kind: :full, core: "yes"}}), :run)

    assert core_message =~ ":core"

    assert {:error, %Error{type: :usage, message: ref_message}} =
             Request.validate(request(c, %{scope: %{kind: :since, ref: :main}}), :run)

    assert ref_message =~ ":ref"

    assert {:error, %Error{type: :usage, message: files_message}} =
             Request.validate(request(c, %{scope: %{kind: :files, files: "lib/a.ex"}}), :run)

    assert files_message =~ ":files"

    assert {:error, %Error{type: :usage, message: extra_message}} =
             Request.validate(request(c, %{scope: %{kind: :full, paths: []}}), :run)

    assert extra_message =~ ":paths"
  end

  test "keys must be atoms and the request a map", c do
    assert {:error, %Error{message: "invalid request: keys must be atoms" <> _}} =
             Request.validate(Map.put(request(c), "root", "/p"), :run)

    assert {:error, %Error{type: :usage, message: "invalid request: expected a map" <> _}} =
             Request.validate([root: "/p"], :run)
  end

  test "check takes ids in place of lane and scope, and none of run's internal keys", c do
    check = %{root: "/p", config: c.config, ids: ["abcd"]}
    assert {:ok, ^check} = Request.validate(check, :check)

    assert {:error, %Error{message: missing}} =
             Request.validate(Map.delete(check, :ids), :check)

    assert missing =~ ":ids"

    assert {:error, %Error{message: unknown}} =
             Request.validate(Map.put(check, :record?, true), :check)

    assert unknown =~ "unknown options [:record?]"
  end
end
