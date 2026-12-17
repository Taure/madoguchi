# 8. Server-to-client notifications over a GET event stream

Date: 2026-12-05

## Status

Accepted.

## Context

A client fetches `tools/list` once, after `initialize`, and keeps the answer.
When a server's tool set changes while clients are connected (a hot code
load, a deploy, tools enabled by configuration), those clients keep calling
with the old list: they miss new tools and new arguments and cannot tell
their copy is stale. MCP's answer is the `notifications/tools/list_changed`
notification, which a server may send when it advertised
`capabilities.tools.listChanged`. Over Streamable HTTP, server-initiated
messages travel on an SSE stream the client opens with a GET on the MCP
endpoint.

Until now the HTTP transport answered POST only and every other method with
`405`, so a madoguchi server had no way to tell a client anything it did not
ask for.

## Decision

- **Opt-in per server.** A server definition gains `notifications`
  (`#{group => term(), on_open => [binary()]}`). With it, the handler answers
  a GET that accepts `text/event-stream` with a `200` SSE stream and the
  server advertises `tools.listChanged`. Without it, GET stays `405`.
- **Same guards as POST.** The GET runs the `Origin` and
  `MCP-Protocol-Version` checks of ADR 0002; an `Accept` without
  `text/event-stream` gets `406`.
- **Fan-out through `pg`.** Each open stream joins the group
  `{stream, Group}` in a `pg` scope owned by madoguchi's application
  (`madoguchi_app` -> `madoguchi_sup` -> `pg`). `madoguchi:notify/2` sends a
  JSON-RPC notification to every member on every connected node;
  `madoguchi:tools_changed/1` is the `tools/list_changed` shorthand. `group`
  defaults to the server's `name`. Groups are cluster-wide: two servers with
  the same name on connected nodes share one. A consumer hosting several
  servers or tenants should name groups `{App, Name}`.
- **Counting in one process.** `pg` is for broadcast only. Limits are kept by
  `madoguchi_slots`, a gen_server that takes every slot a stream needs (one
  for its group, one for its peer address) in a single call or none, monitors
  the stream and frees them when it exits. Checking a count and joining
  separately let a burst of GETs pass the limit many times over; one process
  serialising the check does not. `pg` and `madoguchi_slots` restart together
  (`one_for_all`), and every stream monitors both and ends if either goes
  down, so after a restart no stream is open that the fresh counts miss.
- **Announce on open.** Methods in `on_open` are sent as soon as a stream
  opens. A client that reconnects after a restart cannot know the server
  changed; `on_open => [~"notifications/tools/list_changed"]` makes it
  refetch.
- **Plain handler loop.** The stream is a receive loop inside the handler's
  `init/2`, not a `cowboy_loop` handler, so a route module that wraps
  `madoguchi_http_handler:init/2` (to add authentication, say) needs no
  `info/3` of its own. The loop calls itself fully qualified, and every call
  from `init/2` down to it is a tail call, so no frame of an older module
  stays on the stream's stack: a code load (the event this feature
  announces) moves open streams to the new module at their next wake-up
  instead of killing them when the old code is purged. A second load before
  that wake-up still kills them, so call `tools_changed/1` (or any notify)
  after each load; it wakes them. Streams opened by v0.1.7 end cleanly at
  their first wake-up after the upgrade, and the client reconnects. The loop
  discards messages it does not handle and ends only on the `DOWN` of its own
  monitors; to end streams early, exit their processes. The process ends
  when the connection closes; `pg` and `madoguchi_slots` drop it.
- **Bounded.** Per node, a group holds at most `max_streams` (default 100)
  streams and one peer address at most `max_streams_per_peer` (default 4) of
  them; a GET beyond either gets `503`, and refusals are logged at most once
  per interval with a count. A stream ends after `max_stream_age` (default one
  hour) so the client reconnects and authenticates again; a deadline checked
  between waits frees the slot. A keepalive comment goes out after
  `keepalive` ms (default 25000, at least 1000) of silence, and
  `start_http/2` sets `reset_idle_timeout_on_send` so the listener's idle
  timeout counts those writes. A hand-mounted route must set that option
  itself. `start_http/2` refuses invalid limits with
  `{error, {bad_option, Name}}`; a hand-mounted route with a bad option
  answers `500`. That error, a missing `pg` scope, a rejected origin and an
  unsupported protocol version are each logged at most once per interval,
  with a count of those held back, so a request flood cannot flood the log.
- **Single-line data.** A stream drops a message whose data holds CR or LF,
  so a raw send from another process cannot inject SSE fields. Events are
  written with `cowboy_req:stream_events/3`.
- **Stdio stays request-response.** Stdio has no channel for
  server-initiated messages, so the stdio transport ignores
  `notifications` and does not advertise `listChanged`.

Only `tools.listChanged` is advertised. `notify/2` takes any method, so
resources and prompts can follow without a new transport.

## Consequences

**Positive.** A server can keep connected clients' tool lists current, with
no change to servers that do not opt in. The pure dispatcher is untouched
apart from the capability flag.

**Negative.** madoguchi now has an application callback and a supervised
`pg` scope: a consumer that mounts the handler by hand must start the
`madoguchi` application (listing it in its own `applications` does that),
or a GET gets `503`. Each open stream holds one process for its lifetime,
which the limits bound; behind a reverse proxy every client shares the
proxy's address, so `max_streams_per_peer` must be raised there and
per-client limits kept at the proxy. There is no resumability
(`Last-Event-ID`): a notification sent while a client is disconnected is
lost, which `on_open` covers for the tool list.
