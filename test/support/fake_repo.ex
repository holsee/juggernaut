defmodule Juggernaut.FakeRepo do
  @moduledoc "Stands for an Ecto repo in tests: `config/0` names a database."
  @spec config() :: keyword()
  def config, do: [database: "jg_fake_test_jg1", pool_size: 2]
end
