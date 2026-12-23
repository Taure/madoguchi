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
  default. `beam_process_state` and `beam_eval` are further opt-ins:
  `tools(#{state => true, eval => true})`.
- **Tools.** `beam_node` (release, uptime, memory, counts, running
  applications), `beam_supervision_tree`, `beam_process_info` (message
  queue length, never its contents; two process-dictionary keys, never the
  dictionary), `beam_recent_logs`, `beam_module_info` (exports and EEP-48
  docs, without loading the module) and `beam_ets_tables` (metadata, never
  contents). All carry `readOnlyHint`.
- **Serving.** `madoguchi_beam:start_http/2` is `madoguchi:start_http/2`
  with `ip` forced to loopback and `allowed_origins` forced to `[]`. The
  default `same_host` check compares `Origin` with `Host`, and after a DNS
  rebind both name the attacker, so it does not protect these tools; an
  empty allow-list rejects every request carrying `Origin`, which every
  browser request does. It does not wait for the Host allowlist (ADR 0009,
  PR #12).
- **Bounded output.** Terms are pruned under a node budget and a depth
  limit, binaries are cut, integers over 1024 bits are elided, and every
  output is capped at 16 KiB. Supervision walks and state fetches run in a
  separate, unlinked process with a heap cap and a timeout, so a huge or
  stuck process costs the caller neither memory nor a hang. Supervisors
  with over 1000 children are counted, not listed.
- **Redaction.** Values under keys that look sensitive (password, secret,
  token, cookie, session, ...; atom, binary or string keys) are replaced at
  every level, in rendered terms, log reports and log format arguments. The
  list extends via the `beam_redact` application env. Key redaction is a
  best effort: record fields and free text are not recognised.
- **The cookie never leaves.** The distribution cookie is redacted by
  value: an atom, binary or string equal to it becomes `'[redacted]'`, and
  its text is replaced in every final output, `beam_eval`'s included. A
  leaked cookie is remote code execution over distribution, with or
  without `beam_eval`.
- **Process state through `sys:get_status/2`.** Only the `State` section is
  returned, so a `format_status` callback that hides fields keeps them
  hidden; the process dictionary and debug data are dropped. Only
  `proc_lib` processes are asked (a system message to a plain receive loop
  stays in its mailbox or kills it). Processes that hold node credentials
  or configuration are refused by registered name: `auth`, `net_kernel`,
  `erl_epmd`, `init`, `application_controller`, `global_name_server`,
  `global_group`, `logger`, `user`, `user_drv`, `ssl_manager`,
  `ssl_pem_cache`.
- **Untrusted data is labelled.** Log and process-state output start with a
  line telling the agent the text is untrusted data from the node, since a
  log line can carry text an attacker wrote.
- **No atom creation from input.** Process names resolve through
  `binary_to_existing_atom/1`; a module name with no atom yet resolves by
  reading the name out of a `.beam` file on the code path.
- **Logs on demand.** `madoguchi_beam_log_buffer` is a logger handler plus
  an owning process that the user adds to their own supervision tree. It
  keeps the last N events (default 500, at most 10000) in a fixed set of
  ETS slots, each formatted on one line and capped at 2 KiB. Its init
  removes a stale handler first, so a restart after a kill does not fail
  with `already_exist` and take the parent supervisor down.
- **`beam_eval` is off twice.** It is not in `tools/0`;
  `tools(#{eval => true})` lists it. Listed, it still refuses unless the
  `madoguchi` application env `beam_eval` is exactly `true`. So enabling it
  takes a code change and a config change, and a production config that
  leaves the key out cannot run it even if the code lists it. Each call is
  logged at `notice` with the code's size and hash, not the code. Code runs
  in a fresh process with a heap cap and a timeout (default 5 s, at most
  30 s); its I/O is captured and returned, never written to the node's
  stdout, where on the stdio transport it would corrupt the MCP stream. The
  guide recommends the stdio transport for a server that lists it, a
  dev-only config profile, and never allow-listing it in the client.

## Consequences

**Positive.** An agent can check its work against the running node:
whether a process started, what state it holds, what the last error said.
The core is untouched, and a server that does not list the tools is
unchanged. Every output has a known ceiling.

**Negative.** These tools expose internals to whoever can reach the
endpoint. They are for development nodes. On loopback, any local process
can reach the port, so `beam_eval` over HTTP is acceptable only on a
single-user machine; anything wider needs the deferred token-verification
seam (issue #8). Key redaction can miss secrets held in records or plain
strings. The log buffer's ETS table is public, so any process on the node
can read captured events. `beam_eval` can do anything the node can:
processes it spawns outlive the call, scanning its code creates atoms, and
code that wants the cookie can get it past the output redaction. If the
tools grow a dependency or their own release cadence, they move to a
companion repo, as ADR 0001 plans for bridges.
