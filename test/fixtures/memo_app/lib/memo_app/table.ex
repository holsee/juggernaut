defmodule MemoApp.Table do
  @moduledoc "Owns the public ETS table `MemoApp.Memo` writes its memo into."
  use GenServer

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl GenServer
  def init(nil) do
    :ets.new(:memo_app_memo, [:named_table, :public, :set])
    {:ok, nil}
  end
end
