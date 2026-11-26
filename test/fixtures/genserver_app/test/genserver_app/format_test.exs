defmodule GenserverApp.FormatTest do
  use ExUnit.Case, async: true

  alias GenserverApp.Format

  setup_all do
    %{banner: Format.banner("totals")}
  end

  setup do
    on_exit(fn -> Format.footer(1) end)
    :ok
  end

  test "label signs a positive number", context do
    assert Format.label(3) == "+3"
    assert context.banner == "== TOTALS =="
  end

  test "label leaves zero alone" do
    assert Format.label(0) == "0"
  end
end
