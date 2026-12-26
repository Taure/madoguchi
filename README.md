# madoguchi

[![CI](https://github.com/Taure/madoguchi/actions/workflows/ci.yml/badge.svg)](https://github.com/Taure/madoguchi/actions/workflows/ci.yml)
[![OTP](https://img.shields.io/badge/OTP-29%2B-blue)](https://www.erlang.org)
[![License: MIT](https://img.shields.io/badge/License-MIT-green.svg)](https://github.com/Taure/madoguchi/blob/main/LICENSE)

**窓口** ("service window") - an MCP server framework for the BEAM.

madoguchi turns any BEAM service into a [Model Context Protocol](https://modelcontextprotocol.io)
server, so agents - Claude Code, Cursor, or a [gakudan](https://github.com/Taure/gakudan)
agent - can call your tools over the wire. It serves the Streamable HTTP and
stdio transports, JSON-RPC 2.0, protocol version `2025-11-25` and negotiates
`2025-06-18` for older clients (the revision gakudan's MCP client speaks, so the
two interoperate end to end).

The protocol core is transport-agnostic: `madoguchi:dispatch/2` is a pure
function from a JSON-RPC message to a response, with no web dependency. A
bundled Cowboy handler serves it over HTTP, and the same dispatcher drops into
a Nova controller in ~12 lines (see the [guide](docs/getting-started.md)).

Because it is a BEAM library, tools can be authored in Erlang, Elixir, Gleam, or
LFE. Because MCP is a language-agnostic protocol, the servers you build are
callable by any MCP client in any language.

## Install

```erlang
%% rebar.config
{deps, [{madoguchi, {git, "https://github.com/Taure/madoguchi.git", {branch, "main"}}}]}.
```

## 60-second tour

Define a tool:

```erlang
-module(weather_tool).
-behaviour(madoguchi_tool).
-export([name/0, description/0, input_schema/0, call/1]).

name() -> ~"get_weather".
description() -> ~"Current weather for a city.".

input_schema() ->
    #{~"type" => ~"object",
      ~"properties" => #{~"city" => #{~"type" => ~"string"}},
      ~"required" => [~"city"]}.

call(#{~"city" := City}) ->
    {ok, <<"Sunny in ", City/binary>>}.
```

Serve it:

```erlang
Server = #{name => ~"weather", version => ~"1.0.0", tools => [weather_tool]},
{ok, _} = madoguchi:start_http(Server, #{port => 8080}).
```

Any MCP client can now `initialize`, `tools/list`, and `tools/call` against
`http://localhost:8080/mcp`.

## The tool behaviour

A tool is a module implementing four callbacks:

| Callback | Returns |
| --- | --- |
| `name/0` | the tool name (binary) |
| `description/0` | a human description (binary) |
| `input_schema/0` | a JSON Schema object (map) |
| `call/1` | `{ok, binary()}`, `{ok, [content()]}`, `{ok, [content()], map()}`, or `{error, binary()}` |

A `call/1` that returns `{error, _}` or crashes becomes an MCP tool error
(`isError => true`) on that call - it never takes down the server.

Tools may also declare optional `title/0`, `annotations/0` (read-only /
destructive / idempotent / open-world hints), and `output_schema/0`; with an
output schema a tool can return `{ok, Content, Structured}` and the result
carries `structuredContent`. Content is not limited to text - build blocks with
`madoguchi_tool:text/1`, `image/2`, `audio/2`, `resource_link/2`, and
`embedded/1`.

## Mounting

- **Standalone:** `madoguchi:start_http/1,2` starts a Cowboy listener serving
  the MCP endpoint. It binds `127.0.0.1` by default (set `ip => {0, 0, 0, 0}` to
  expose it), checks the `Host` header against `allowed_hosts` (DNS-rebinding
  protection), validates the `Origin` header against `allowed_origins`, and
  enforces `Accept` / `MCP-Protocol-Version`. See
  [SECURITY.md](SECURITY.md).
- **stdio (local launch):** `madoguchi_stdio:start/1` runs a newline-delimited
  JSON-RPC loop over stdin/stdout - the transport a client uses when it launches
  the server as a subprocess.
- **Notifications:** with `notifications` in the server definition, a client
  can hold a GET event stream open and `madoguchi:tools_changed/1` tells it to
  refetch `tools/list` (see the guide).
- **Inside your app:** mount `madoguchi_http_handler` as a route on your own Cowboy
  listener, or call `madoguchi:dispatch/2` from a Nova controller / Plug. The
  [getting-started guide](docs/getting-started.md) shows the Nova pattern.

## Let an agent look inside your running node

`madoguchi_beam` is an opt-in tool set, in the spirit of Elixir's Tidewave,
that lets a coding agent introspect the live BEAM node it is working on, so
it checks its work against the running system instead of guessing. Add it to
a server on a development node and serve it with `madoguchi_beam:start_http/2`,
which binds loopback and refuses every browser request:

```erlang
Server = #{name => ~"myapp-dev", version => ~"1.0.0", tools => madoguchi_beam:tools()},
{ok, _} = madoguchi_beam:start_http(Server, #{port => 4040}).
```

Then point Claude Code at it in `.mcp.json`:

```json
{
  "mcpServers": {
    "myapp": {"type": "http", "url": "http://127.0.0.1:4040/mcp"}
  }
}
```

Tools: `beam_node`, `beam_supervision_tree`, `beam_process_info`,
`beam_recent_logs`, `beam_module_info` and `beam_ets_tables`. Every output is
depth-limited, size-capped and redacted, the distribution cookie included.
`beam_process_state` and `beam_eval` are separate opt-ins, and `beam_eval`
also needs a config flag. Development nodes only; see the
[guide](docs/getting-started.md#introspecting-a-running-node) and
[ADR 0011](docs/adr/0011-beam-introspection-tools.md).

## Roadmap

Deferred from this core: a `madoguchi_nova` bridge (config-driven controller +
plugin-based auth); a token-verification seam for authorization; and
input-schema validation.

## License

MIT.
