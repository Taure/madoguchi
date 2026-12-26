# Security

## Transport hardening

The bundled HTTP transport (`madoguchi_http_handler`, `madoguchi:start_http/2`)
enforces the MCP Streamable HTTP security and interop MUSTs:

- **Host validation (DNS-rebinding protection).** The `Host` header must name
  an allowed host, checked before anything else; otherwise `421`. With
  `start_http/2` the default is `loopback` (`localhost`, `127.0.0.1`,
  `[::1]`) when bound to loopback and `any` otherwise; a route mounted by hand
  defaults to `loopback`. A network-exposed server should set
  `allowed_hosts` to the names it is reached by.
- **Origin validation.** A present `Origin` header must be allowed. Default
  policy `same_host` accepts only same-host origins; configure
  `allowed_origins` (`any` or an explicit list) to widen it. A rejected
  origin gets `403`. On its own this does not stop DNS rebinding (the rebound
  Origin and Host match), which is why the Host check comes first.
- **Loopback bind by default.** `start_http/2` binds `127.0.0.1` unless `ip` is
  set, so a local server is not exposed on every interface. Set
  `ip => {0, 0, 0, 0}` to bind all interfaces deliberately.
- **Protocol-version check.** A present `MCP-Protocol-Version` header that names
  an unsupported revision gets `400`.
- **Accept negotiation.** A present `Accept` that does not admit
  `application/json` gets `406`.
- **Notification streams.** Off unless the server sets `notifications`. A GET
  stream passes the same `Origin` and protocol-version checks and must accept
  `text/event-stream` (else `406`). Open streams are counted by one process
  (`madoguchi_slots`), so a burst cannot pass a limit: per node each group
  holds at most `max_streams` (default 100) and each peer address at most
  `max_streams_per_peer` (default 4) per group; beyond either a GET gets
  `503`, logged at most once per interval with a count. Behind a reverse proxy
  every client shares the proxy's address, so raise `max_streams_per_peer`
  there and limit per client at the proxy.
- **Stream lifetime.** Authentication done before the handler (a wrapping
  route, a middleware) runs once, when the stream opens. A stream is ended
  after `max_stream_age` (default one hour) and the client reconnects, which
  authenticates it again: set `max_stream_age` at or under the lifetime of
  the credential that opened it. An HTTP/2 client that advertises a zero flow
  control window can still hold a write; set the listener's HTTP/2 send and
  idle timeouts (`idle_timeout`, `send_timeout`) to bound it.
- **Notification payloads.** A stream drops any message whose data contains a
  CR or LF, so no process can inject SSE fields into it; `madoguchi:notify/2`
  always sends single-line JSON.

## BEAM introspection tools

`madoguchi_beam` (ADR 0011) is opt-in and meant for development nodes. Its
tools read live process data, log events and table metadata.

- Serve them with `madoguchi_beam:start_http/2`. It forces a loopback bind,
  `allowed_hosts => loopback` and `allowed_origins => []`, whatever you pass,
  so no browser can reach them, DNS rebinding included.
- Outputs are capped. Values under sensitive-looking keys are redacted, and
  so is the distribution cookie, by value, in every output.
- `beam_process_state` is a separate opt-in. It goes through
  `sys:get_status/2`, so `format_status` redaction holds. It refuses
  processes that hold node credentials (`auth`, `net_kernel`, `init`,
  `application_controller`, ...).
- `beam_eval` runs arbitrary code. It works only when it is both listed
  (`madoguchi_beam:tools(#{eval => true})`) and enabled
  (`{madoguchi, [{beam_eval, true}]}`). Every call is logged with the code's
  size and hash. Prefer the stdio transport for it, and never allow-list it
  in the client. Over HTTP it is safe only on a single-user machine until
  request authentication exists.
- The log buffer's ETS table is public: any process on the node can read the
  captured events.

Client-facing error bodies are generic; rejection details are logged via
`?LOG_*` reports and never leaked to the client. A token-verification seam for
authorization is planned; a full OAuth authorization server is out of scope and
belongs in a companion.

## Reporting

Report vulnerabilities privately via GitHub Security Advisories on this
repository. Please do not open public issues for security reports.

## Dependency advisories

CI runs `rebar3 audit` and fails on any advisory of severity `low` or higher.
Advisories that have no upstream fix and do not apply to madoguchi are listed
here and skipped via the `audit-ignores` CI input. Each entry is revisited when
an upstream fix ships.

None are skipped today: cowboy 2.22.0 with cowlib 2.23.0 and ranch 2.5.0
clears every advisory known for the locked versions.
