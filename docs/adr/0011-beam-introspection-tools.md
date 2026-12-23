# 11. Opt-in BEAM introspection tools

Date: 2026-12-23

## Status

Proposed.

## Context

A coding agent working on an Erlang system guesses at what the running node
is doing: which processes exist, what a gen_server holds, what was just
logged, what a module exports. Elixir has Tidewave, an MCP server that lets
the agent ask the live node instead. Erlang has nothing comparable, and
madoguchi already turns a BEAM node into an MCP server.

The tools are generic: none is about one consumer, and they need only OTP.
But they are not protocol machinery. ADR 0001 keeps the core to primitives
(behaviours, a pure dispatcher, transports), so the tools must not change
what a server exposes by default, and they must not grow the core's
surface.

The tools also cross a trust line the rest of madoguchi does not. They read
process state, log events and table metadata; an `eval` tool runs code.
Process state and logs hold secrets. An unbounded `sys:get_state/1` of a
large process can fill the agent's context, or the caller's heap.

## Decision

Ship the tools in this repo, in their own `madoguchi_beam*` namespace,
outside the core. The core does not call them, start them or list them.

- **Opt-in.** `madoguchi_beam:tools/0` returns the read-only tools; a
  server lists them like any other tool modules. Nothing is registered by
  default.
- **Tools.** `beam_node` (release, uptime, memory, counts, running
  applications), `beam_supervision_tree`, `beam_process_info` (message
  queue length, never its contents), `beam_process_state`
  (`sys:get_state/2`), `beam_recent_logs`, `beam_module_info` (exports and
  EEP-48 docs, without loading the module) and `beam_ets_tables`
  (metadata, never contents). All carry `readOnlyHint`.
- **Bounded output.** Terms are pruned under a node budget and a depth
  limit, binaries are cut, and every output is capped at 16 KiB.
  Supervision walks and state fetches run in a separate, unlinked process
  with a heap cap and a timeout, so a huge or stuck process costs the
  caller neither memory nor a hang.
- **Redaction.** Values under keys that look sensitive (password, secret,
  token, cookie, session, ...) are replaced in rendered terms and in map
  log reports. The list extends via the `beam_redact` application env. It
  is a best effort: record fields and free text are not recognised.
- **No atom creation from input.** Process names resolve through
  `binary_to_existing_atom/1`; a module name with no atom yet resolves by
  reading the name out of a `.beam` file on the code path.
- **Logs on demand.** `madoguchi_beam_log_buffer` is a logger handler plus
  an owning process that the user adds to their own supervision tree. It
  keeps the last N events (default 500, at most 10000) in a fixed set of
  ETS slots, each formatted on one line and capped at 2 KiB.
- **`beam_eval` is off twice.** It is not in `tools/0`;
  `tools(#{eval => true})` lists it. Listed, it still refuses unless the
  `madoguchi` application env `beam_eval` is exactly `true`. So enabling it
  takes a code change and a config change, and a production config that
  leaves the key out cannot run it even if the code lists it. Each call is
  logged at `notice`. Code runs in a fresh process with a heap cap and a
  timeout (default 5 s, at most 30 s); its I/O is captured and returned,
  never written to the node's stdout, where on the stdio transport it
  would corrupt the MCP stream.

## Consequences

**Positive.** An agent can check its work against the running node:
whether a process started, what state it holds, what the last error said.
The core is untouched, and a server that does not list the tools is
unchanged. Every output has a known ceiling.

**Negative.** These tools expose internals to whoever can reach the
endpoint. They are for development nodes on loopback. Until the Host
allowlist (ADR 0009, PR #12) lands, serve them with
`allowed_origins => []`, which rejects every browser-originated request
and so DNS rebinding. Redaction can miss secrets held in records or plain
strings. `beam_eval` can do anything the node can: processes it spawns
outlive the call, and scanning its code creates atoms. If the tools grow a
dependency or their own release cadence, they move to a companion repo,
as ADR 0001 plans for bridges.
