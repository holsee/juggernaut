# gen_tcp and crypto for the server socket (OTP 29)

Use: the socket of `mix juggernaut.server` (`DESIGN.md` §12) and the token check. Built into
OTP (`kernel`, `crypto`); not Hex dependencies. `:crypto` is listed in
`extra_applications`.

Sources: <https://www.erlang.org/doc/apps/kernel/gen_tcp.html>,
<https://www.erlang.org/doc/apps/kernel/inet.html> (`packet`, `packet_size`),
<https://www.erlang.org/doc/apps/crypto/crypto.html> (`hash_equals/2`).

## What matters

- `:gen_tcp.listen(0, ip: {127, 0, 0, 1})` binds the loopback interface only, on a port
  the system picks; `:inet.port/1` reads it back. Nothing listens on other interfaces.
- `{:packet, 4}`: every send is prefixed with a 4-byte big-endian length, and with
  `active: false`, `:gen_tcp.recv(socket, 0)` returns exactly one whole frame. The default
  `packet_size` is 0 (no limit), so a peer could announce a huge frame; the server only
  reads frames from clients that already hold the token file, and decodes them only as
  JSON (`Jason.decode/1`), never with `:erlang.binary_to_term/1`.
- `:gen_tcp.accept/1` in a loop, `controlling_process/2` handing each socket to its own
  process: a slow or silent client blocks only its own process (the first `recv` has a
  10 s timeout).
- Closing the listen socket makes a pending `accept/1` return `{:error, :closed}`; the
  acceptor ends there.
- `:crypto.hash_equals/2` compares in constant time and raises when the binaries differ in
  size, so the token's size is checked first (a wrong size is refused as an invalid token).
- The token file is written with `File.chmod!(path, 0o600)`; on a Windows host bind mount
  the mode bits are not enforced (the dev image runs on Linux, where they are).

## Measured in the S1 test (`test/juggernaut/server_test.exs`)

- A request with another token gets `{"error":"invalid token","exit":2}` and nothing runs.
- Two requests sent at once: the second is told `{"queued":1}`, then `{"queued":0}` when
  it starts.
