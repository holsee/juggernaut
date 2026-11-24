## Juggernaut mutation run `20261124T044719Z-9f05`

**Verdict: fail** (exit 1) · gate lane · full · commit `eb243cb`

| Mutants | Killed | Survived | No coverage | Timeouts | Ignored | Pending | Reused | Score | Core |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 189 | 159 | 24 | 6 | 13 | 0 | 0 | 0 | 84.1% | - |

### Failed rules

- changed: `lib/genserver_app/format.ex` scored 57.1%, threshold 80
- changed: `lib/genserver_app/greeter.ex` scored 78.9%, threshold 80

### Files

| File | Score | Threshold |  |
| --- | --- | --- | --- |
| `lib/genserver_app/application.ex` | 87.5% | 80 |  |
| `lib/genserver_app/counter.ex` | 94.9% | 80 |  |
| `lib/genserver_app/format.ex` | 57.1% | 80 |  |
| `lib/genserver_app/greeter.ex` | 78.9% | 80 |  |
| `lib/genserver_app/listener.ex` | 93.9% | 80 |  |

### Survivors (1-20 of 30)

#### `lib/genserver_app/application.ex`

- **survived** `Application.start/2:alias:59b3c4f` line 14, `alias` in `GenserverApp.Application.start/2`
  - tests ran: `test/genserver_app/greeter_test.exs:4`, `test/genserver_app/format_test.exs:20`, `test/genserver_app/format_test.exs:15`, `test/genserver_app/counter_test.exs:17`, `test/genserver_app/counter_test.exs:11`, `test/genserver_app/counter_test.exs:6`, `test/genserver_app/listener_test.exs:6`
  - verify: `mix juggernaut.check 59b3c4f`

  ```diff
  @@ -14 +14 @@
  -    Supervisor.start_link(children, strategy: :one_for_one, name: GenserverApp.Supervisor)
  +    Supervisor.start_link(children, strategy: :one_for_one, name: Juggernaut.Sentinel)
  ```

- **survived** `Application.start/2:atom:af12fc8` line 14, `atom` in `GenserverApp.Application.start/2`
  - tests ran: `test/genserver_app/greeter_test.exs:4`, `test/genserver_app/format_test.exs:20`, `test/genserver_app/format_test.exs:15`, `test/genserver_app/counter_test.exs:17`, `test/genserver_app/counter_test.exs:11`, `test/genserver_app/counter_test.exs:6`, `test/genserver_app/listener_test.exs:6`
  - verify: `mix juggernaut.check af12fc8`

  ```diff
  @@ -14 +14 @@
  -    Supervisor.start_link(children, strategy: :one_for_one, name: GenserverApp.Supervisor)
  +    Supervisor.start_link(children, strategy: :one_for_one, juggernaut: GenserverApp.Supervisor)
  ```

#### `lib/genserver_app/counter.ex`

- **survived** `Counter.start_link/1:integer:6823651` line 8, `integer:succ` in `GenserverApp.Counter.start_link/1`
  - tests ran: `test/genserver_app/greeter_test.exs:4`, `test/genserver_app/format_test.exs:20`, `test/genserver_app/format_test.exs:15`, `test/genserver_app/counter_test.exs:17`, `test/genserver_app/counter_test.exs:11`, `test/genserver_app/counter_test.exs:6`, `test/genserver_app/listener_test.exs:6`
  - verify: `mix juggernaut.check 6823651`

  ```diff
  @@ -8 +8 @@
  -  def start_link(_opts), do: GenServer.start_link(__MODULE__, 0, name: __MODULE__)
  +  def start_link(_opts), do: GenServer.start_link(__MODULE__, 1, name: __MODULE__)
  ```

- **survived** `Counter.start_link/1:integer:d22dda0` line 8, `integer:pred` in `GenserverApp.Counter.start_link/1`
  - tests ran: `test/genserver_app/greeter_test.exs:4`, `test/genserver_app/format_test.exs:20`, `test/genserver_app/format_test.exs:15`, `test/genserver_app/counter_test.exs:17`, `test/genserver_app/counter_test.exs:11`, `test/genserver_app/counter_test.exs:6`, `test/genserver_app/listener_test.exs:6`
  - verify: `mix juggernaut.check d22dda0`

  ```diff
  @@ -8 +8 @@
  -  def start_link(_opts), do: GenServer.start_link(__MODULE__, 0, name: __MODULE__)
  +  def start_link(_opts), do: GenServer.start_link(__MODULE__, -1, name: __MODULE__)
  ```

- **survived** `Counter.init/1:integer:2a34be8` line 19, `integer:succ` in `GenserverApp.Counter.init/1`
  - tests ran: `test/genserver_app/greeter_test.exs:4`, `test/genserver_app/format_test.exs:20`, `test/genserver_app/format_test.exs:15`, `test/genserver_app/counter_test.exs:17`, `test/genserver_app/counter_test.exs:11`, `test/genserver_app/counter_test.exs:6`, `test/genserver_app/listener_test.exs:6`
  - verify: `mix juggernaut.check 2a34be8`

  ```diff
  @@ -19 +19 @@
  -  def init(total), do: {:ok, %{total: total, ticks: 0}}
  +  def init(total), do: {:ok, %{total: total, ticks: 1}}
  ```

- **survived** `Counter.init/1:integer:4828de8` line 19, `integer:pred` in `GenserverApp.Counter.init/1`
  - tests ran: `test/genserver_app/greeter_test.exs:4`, `test/genserver_app/format_test.exs:20`, `test/genserver_app/format_test.exs:15`, `test/genserver_app/counter_test.exs:17`, `test/genserver_app/counter_test.exs:11`, `test/genserver_app/counter_test.exs:6`, `test/genserver_app/listener_test.exs:6`
  - verify: `mix juggernaut.check 4828de8`

  ```diff
  @@ -19 +19 @@
  -  def init(total), do: {:ok, %{total: total, ticks: 0}}
  +  def init(total), do: {:ok, %{total: total, ticks: -1}}
  ```

#### `lib/genserver_app/format.ex`

- **survived** `Format.label/1:integer:c19ab73` line 7, `integer:succ` in `GenserverApp.Format.label/1`
  - tests ran: `test/genserver_app/format_test.exs:20`, `test/genserver_app/format_test.exs:15`
  - verify: `mix juggernaut.check c19ab73`

  ```diff
  @@ -7 +7 @@
  -  def label(n) when n > 0, do: "+" <> Integer.to_string(n)
  +  def label(n) when n > 1, do: "+" <> Integer.to_string(n)
  ```

- **survived** `Format.footer/1:arithmetic:0581d36` line 12, `arithmetic:-` in `GenserverApp.Format.footer/1`
  - tests ran: `test/genserver_app/format_test.exs:20`, `test/genserver_app/format_test.exs:15`
  - verify: `mix juggernaut.check 0581d36`

  ```diff
  @@ -12 +12 @@
  -  def footer(count), do: "-- " <> Integer.to_string(count + 1) <> " --"
  +  def footer(count), do: "-- " <> Integer.to_string(count - 1) <> " --"
  ```

- **survived** `Format.footer/1:integer:1a5a6f8` line 12, `integer:zero` in `GenserverApp.Format.footer/1`
  - tests ran: `test/genserver_app/format_test.exs:20`, `test/genserver_app/format_test.exs:15`
  - verify: `mix juggernaut.check 1a5a6f8`

  ```diff
  @@ -12 +12 @@
  -  def footer(count), do: "-- " <> Integer.to_string(count + 1) <> " --"
  +  def footer(count), do: "-- " <> Integer.to_string(count + 0) <> " --"
  ```

- **survived** `Format.footer/1:integer:88fd764` line 12, `integer:succ` in `GenserverApp.Format.footer/1`
  - tests ran: `test/genserver_app/format_test.exs:20`, `test/genserver_app/format_test.exs:15`
  - verify: `mix juggernaut.check 88fd764`

  ```diff
  @@ -12 +12 @@
  -  def footer(count), do: "-- " <> Integer.to_string(count + 1) <> " --"
  +  def footer(count), do: "-- " <> Integer.to_string(count + 2) <> " --"
  ```

- **survived** `Format.footer/1:operand_swap:236c9e4` line 12, `operand_swap` in `GenserverApp.Format.footer/1`
  - tests ran: `test/genserver_app/format_test.exs:20`, `test/genserver_app/format_test.exs:15`
  - verify: `mix juggernaut.check 236c9e4`

  ```diff
  @@ -12 +12 @@
  -  def footer(count), do: "-- " <> Integer.to_string(count + 1) <> " --"
  +  def footer(count), do: "-- " <> " --" <> Integer.to_string(count + 1)
  ```

- **survived** `Format.footer/1:operand_swap:ca29bbb` line 12, `operand_swap` in `GenserverApp.Format.footer/1`
  - tests ran: `test/genserver_app/format_test.exs:20`, `test/genserver_app/format_test.exs:15`
  - verify: `mix juggernaut.check ca29bbb`

  ```diff
  @@ -12 +12 @@
  -  def footer(count), do: "-- " <> Integer.to_string(count + 1) <> " --"
  +  def footer(count), do: (Integer.to_string(count + 1) <> " --") <> "-- "
  ```

- **survived** `Format.footer/1:return_value:69e92dd` line 12, `return_value:empty` in `GenserverApp.Format.footer/1`
  - tests ran: `test/genserver_app/format_test.exs:20`, `test/genserver_app/format_test.exs:15`
  - verify: `mix juggernaut.check 69e92dd`

  ```diff
  @@ -12 +12 @@
  -  def footer(count), do: "-- " <> Integer.to_string(count + 1) <> " --"
  +  def footer(count), do: ""
  ```

- **survived** `Format.footer/1:return_value:afec15d` line 12, `return_value:sentinel` in `GenserverApp.Format.footer/1`
  - tests ran: `test/genserver_app/format_test.exs:20`, `test/genserver_app/format_test.exs:15`
  - verify: `mix juggernaut.check afec15d`

  ```diff
  @@ -12 +12 @@
  -  def footer(count), do: "-- " <> Integer.to_string(count + 1) <> " --"
  +  def footer(count), do: "juggernaut"
  ```

- **survived** `Format.footer/1:string:1c90540` line 12, `string:empty` in `GenserverApp.Format.footer/1`
  - tests ran: `test/genserver_app/format_test.exs:20`, `test/genserver_app/format_test.exs:15`
  - verify: `mix juggernaut.check 1c90540`

  ```diff
  @@ -12 +12 @@
  -  def footer(count), do: "-- " <> Integer.to_string(count + 1) <> " --"
  +  def footer(count), do: "-- " <> Integer.to_string(count + 1) <> ""
  ```

- **survived** `Format.footer/1:string:1d0c0e6` line 12, `string:empty` in `GenserverApp.Format.footer/1`
  - tests ran: `test/genserver_app/format_test.exs:20`, `test/genserver_app/format_test.exs:15`
  - verify: `mix juggernaut.check 1d0c0e6`

  ```diff
  @@ -12 +12 @@
  -  def footer(count), do: "-- " <> Integer.to_string(count + 1) <> " --"
  +  def footer(count), do: "" <> Integer.to_string(count + 1) <> " --"
  ```

- **survived** `Format.footer/1:string:3045f62` line 12, `string:sentinel` in `GenserverApp.Format.footer/1`
  - tests ran: `test/genserver_app/format_test.exs:20`, `test/genserver_app/format_test.exs:15`
  - verify: `mix juggernaut.check 3045f62`

  ```diff
  @@ -12 +12 @@
  -  def footer(count), do: "-- " <> Integer.to_string(count + 1) <> " --"
  +  def footer(count), do: "-- " <> Integer.to_string(count + 1) <> "juggernaut"
  ```

- **survived** `Format.footer/1:string:47f3185` line 12, `string:sentinel` in `GenserverApp.Format.footer/1`
  - tests ran: `test/genserver_app/format_test.exs:20`, `test/genserver_app/format_test.exs:15`
  - verify: `mix juggernaut.check 47f3185`

  ```diff
  @@ -12 +12 @@
  -  def footer(count), do: "-- " <> Integer.to_string(count + 1) <> " --"
  +  def footer(count), do: "juggernaut" <> Integer.to_string(count + 1) <> " --"
  ```

- **no_coverage** `Format.unused/1:arithmetic:b33d518` line 14, `arithmetic:/` in `GenserverApp.Format.unused/1`
  - no test executes this code
  - verify: `mix juggernaut.check b33d518`

  ```diff
  @@ -14 +14 @@
  -  def unused(x), do: x * 2
  +  def unused(x), do: x / 2
  ```

- **no_coverage** `Format.unused/1:integer:11313c0` line 14, `integer:pred` in `GenserverApp.Format.unused/1`
  - no test executes this code
  - verify: `mix juggernaut.check 11313c0`

  ```diff
  @@ -14 +14 @@
  -  def unused(x), do: x * 2
  +  def unused(x), do: x * 1
  ```

_10 more, see `mix juggernaut.survivors --run 20261124T044719Z-9f05 --page 2 --per-page 20 --format markdown`._

### Timings (measured, ms)

| Phase | ms |
| --- | --- |
| plan | 1 |
| mutate | 43 |
| compile | 4156 |
| pool_boot | 1672 |
| probe | 1191 |
| mutants | 63326 |
| boot_lane | 67319 |
| report | 4 |
| **wall** | 137717 |

