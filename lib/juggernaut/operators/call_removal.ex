defmodule Juggernaut.Operators.CallRemoval do
  @moduledoc """
  Replaces a type-preserving transform call with its first argument (Mutare
  `call_removal`); a pipe stage is removed (`xs |> Enum.sort()` → `xs`).

  The transforms: `Enum` and `Stream` ordering and filtering (`sort`, `sort_by`,
  `reverse`, `shuffle`, `uniq`, `uniq_by`, `dedup`, `dedup_by`, `intersperse`),
  `List.flatten/delete/delete_at`, `Map` and `Keyword` `delete/drop/take`, `String`
  case, trim, pad, `reverse`, `normalize` and `slice`, `URI` encoders and decoders, the
  `Date` and `NaiveDateTime` period boundaries, `abs`, `binary_part`, `binary_slice` and
  `:string` `trim/uppercase/lowercase`. In a guard, only `abs`.
  """

  use Juggernaut.Operator, name: :call_removal, positions: [:runtime, :guard]

  alias Juggernaut.Mutator.Calls

  @order ~w(sort sort_by reverse shuffle uniq uniq_by dedup dedup_by intersperse)a
  @string ~w(trim trim_leading trim_trailing downcase upcase capitalize reverse normalize)a ++
            ~w(pad_leading pad_trailing slice)a
  @uri ~w(encode decode encode_www_form decode_www_form)a

  @transforms %{
    Enum => @order,
    Stream => @order -- [:sort, :sort_by, :reverse, :shuffle],
    List => [:flatten, :delete, :delete_at],
    Map => [:delete, :drop, :take],
    Keyword => [:delete, :drop, :take],
    String => @string,
    URI => @uri,
    Date => [:beginning_of_month, :end_of_month, :beginning_of_week, :end_of_week],
    NaiveDateTime => [:beginning_of_day, :end_of_day],
    Kernel => [:abs, :binary_part, :binary_slice],
    :string => [:trim, :uppercase, :lowercase]
  }

  @impl Juggernaut.Operator
  def mutate(node, ctx) do
    with {:ok, %{args: [first | _rest]} = call} <- Calls.resolve(node, ctx),
         true <- removable?(call, ctx) do
      [{nil, first}]
    else
      _other -> []
    end
  end

  defp removable?(%{module: Kernel, fun: :abs}, _ctx), do: true
  defp removable?(_call, %{position: :guard}), do: false
  defp removable?(%{module: module, fun: fun}, _ctx), do: fun in Map.get(@transforms, module, [])
end
