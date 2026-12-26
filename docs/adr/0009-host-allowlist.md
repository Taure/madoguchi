# 9. Host allowlist against DNS rebinding

Date: 2026-12-05

## Status

Accepted. Supersedes the `same_host` Origin decision of ADR 0002 as the
DNS-rebinding defence; the Origin check itself stays.

## Context

ADR 0002 defended against DNS rebinding by comparing the `Origin` header with
the request's `Host` (`same_host`). Under rebinding that comparison proves
nothing: the attacker's page at `http://evil.example` resolves
`evil.example` to `127.0.0.1`, so the browser sends `Origin:
http://evil.example` and `Host: evil.example`. The hosts match and the
request is served; a `tools/list` POST to a loopback server got `200`.

What tells a rebound request apart is the `Host` header alone: a server
bound to loopback is reached as `localhost`, `127.0.0.1` or `[::1]`, never
as a public name.

## Decision

- A new check, `check_host`, runs first in both the POST checks and the
  checks on the GET notification stream (ADR 0008): the `Host`
  header (port stripped, compared lower case) must be in `allowed_hosts`.
  A request that fails gets `421 Misdirected Request` and is logged
  (`mcp_host_rejected`, host clipped to 256 bytes, rate-limited like the
  other rejection logs).
- `allowed_hosts` is `loopback` (`localhost`, `127.0.0.1`, `[::1]`), `any`,
  or a list of host names.
- `start_http/2` defaults it from `ip`: `loopback` for a loopback bind,
  `any` otherwise, since a server exposed on a network is reached by names
  madoguchi cannot know. A route mounted by hand defaults to `loopback`.
- The `Origin` check (`allowed_origins`, default `same_host`) is kept: with
  the Host pinned it still refuses cross-origin browser calls.

## Consequences

**Positive.** A loopback server refuses rebound requests by default, with
no configuration.

**Negative.** A loopback server reached through another name (a hosts-file
alias, a local proxy that keeps the client's `Host`) gets `421` until that
name is listed in `allowed_hosts`. A network-bound server keeps `any` unless
the operator lists its names; operators should, since rebinding can target
any address a browser reaches. A route mounted by hand on a non-loopback
listener must set `allowed_hosts`, or every request is refused.
