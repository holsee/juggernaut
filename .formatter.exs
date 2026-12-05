# Fixture projects under test/fixtures/ are inputs to Juggernaut, written as their tests
# need them (comments placed on purpose), so they are not formatted.
[
  inputs: [
    "{mix,.formatter,.credo}.exs",
    "{config,lib,gates}/**/*.{ex,exs}",
    "test/*.{ex,exs}",
    "test/{examples,gates,juggernaut,mix,support}/**/*.{ex,exs}"
  ]
]
