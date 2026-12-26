# Architecture Decision Records

The decision log for madoguchi. Each ADR captures the *why* behind a behaviour,
a wire-protocol choice, or a contract - the context an agent or contributor
needs before changing it.

## When to write one

Write a new ADR for any new behaviour, capability, transport, or change to an
existing contract (a behaviour callback, a public API shape, the wire format).
Small fixes and refactors that preserve contracts do not need one.

Use the [Nygard format](https://github.com/joelparkerhenderson/architecture-decision-record):
**Context** (the forces), **Decision** (what we chose), **Consequences** (the
trade-offs). Number sequentially; never rewrite a merged ADR - supersede it
with a new one.

## Index

| ADR | Title |
| --- | --- |
| [0001](0001-mcp-server-core.md) | MCP server core |
| [0002](0002-http-transport-security.md) | HTTP transport security and interop guards |
| [0003](0003-stdio-transport.md) | stdio transport |
| [0004](0004-resources.md) | Resources and resource templates |
| [0005](0005-prompts.md) | Prompts |
| [0006](0006-tool-enrichments.md) | Tool enrichments: annotations, structured output, rich content |
| [0007](0007-protocol-2025-11-25.md) | Target protocol revision 2025-11-25 with version negotiation |
| [0008](0008-server-notifications.md) | Server-to-client notifications over a GET event stream |
| [0009](0009-host-allowlist.md) | Host allowlist against DNS rebinding |
| [0010](0010-protocol-2026-07-28.md) | Protocol revision 2026-07-28 (stateless core) |
| [0011](0011-beam-introspection-tools.md) | Opt-in BEAM introspection tools |
