# The raw_calls mix juggernaut.install writes for an Ecto project, positions and all.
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
