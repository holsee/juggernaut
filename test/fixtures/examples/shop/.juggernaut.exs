# Whole-entry Ecto raw_calls, as mix juggernaut.install wrote them before 0.6.0 (a subset).
[
  core: ["lib/shop/**"],
  raw_calls: [
    {Ecto.Query, :from},
    {Ecto.Query, :join},
    {Ecto.Query, :where},
    {Ecto.Query, :select},
    {Ecto.Query, :order_by}
  ]
]
