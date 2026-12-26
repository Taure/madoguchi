# Getting started

madoguchi exposes your BEAM service as an MCP server. This guide builds one from
a tool, then shows the two ways to serve it.

## A tool

A tool is a module implementing `madoguchi_tool`:

```erlang
-module(add_tool).
-behaviour(madoguchi_tool).
-export([name/0, description/0, input_schema/0, call/1]).

name() -> ~"add".
description() -> ~"Add two integers.".

input_schema() ->
    #{~"type" => ~"object",
      ~"properties" => #{~"a" => #{~"type" => ~"integer"},
                         ~"b" => #{~"type" => ~"integer"}},
      ~"required" => [~"a", ~"b"]}.

call(#{~"a" := A, ~"b" := B}) ->
    {ok, integer_to_binary(A + B)}.
```

`call/1` may return `{ok, binary()}` (one text block), `{ok, [content()]}`,
`{ok, [content()], map()}` (structured output), or `{error, binary()}`. An error
or a crash becomes an MCP tool error on that call; the server stays up.

A tool can also implement optional `title/0`, `annotations/0` (read-only /
destructive / idempotent / open-world hints), `output_schema/0`, and `icons/0`.
Content is not limited to text - build image, audio, resource-link, and
embedded-resource blocks with `madoguchi_tool:image/2`, `audio/2`,
`resource_link/2`, and `embedded/1`.

`input_schema/0` and `output_schema/0` are JSON Schema objects; the targeted
protocol revision (`2025-11-25`) assumes the JSON Schema 2020-12 dialect. The
server negotiates `2025-06-18` automatically for older clients.

## A server definition

```erlang
Server = #{name => ~"calculator", version => ~"1.0.0", tools => [add_tool]}.
```

## Serving it, option 1: standalone

```erlang
{ok, _} = madoguchi:start_http(Server, #{port => 8080}).
```

A Cowboy listener now answers MCP at `http://localhost:8080/mcp`. Point any MCP
client at it - Claude Code, Cursor, or gakudan's client.

The listener binds `127.0.0.1` by default so it is reachable only from the local
machine; pass `ip => {0, 0, 0, 0}` to expose it on all interfaces. It checks the
`Host` header against `allowed_hosts` (default `loopback` on a loopback bind,
`any` otherwise; list your host names when you expose it), which stops DNS
rebinding. It also validates the `Origin` header (default `same_host`,
configurable via `allowed_origins`) and enforces `Accept` and
`MCP-Protocol-Version`. See
[SECURITY.md](../SECURITY.md).

## Serving it, option 2: stdio (local launch)

Most local MCP servers are launched as a subprocess and speak newline-delimited
JSON-RPC over stdin/stdout. Run that loop with `madoguchi_stdio:start/1`:

```erlang
%% server entry point (e.g. an escript main/1)
main(_) ->
    Server = #{name => ~"calculator", version => ~"1.0.0", tools => [add_tool]},
    madoguchi_stdio:start(Server).
```

Point a client's `command` at that escript. One JSON-RPC document per line in,
one response line out per request; notifications produce no output. Keep stdout
clean - it carries only MCP messages, so send any logging to stderr.

## Serving it, option 3: inside a Nova app

madoguchi's core is transport-agnostic: `madoguchi:dispatch/2` is a pure
function. In a Nova app you call it from a small controller - no Cowboy handler,
no new dependency (your Nova app already runs on Cowboy).

A controller:

```erlang
-module(myapp_mcp_controller).
-export([handle/1]).

server() ->
    #{name => ~"myapp", version => ~"1.0.0", tools => [add_tool]}.

handle(Req0) ->
    {ok, Body, _Req1} = cowboy_req:read_body(Req0),
    case madoguchi:dispatch(Body, server()) of
        {reply, Response} -> {json, 200, #{}, Response};
        noreply -> {status, 202}
    end.
```

A route in your `nova_router`:

```erlang
{"/mcp", fun myapp_mcp_controller:handle/1, #{methods => [post]}}
```

Put that route in a `security => fun ...:check/1` group and Nova's auth +
plugin pipeline applies to your MCP endpoint like any other route. (A
`madoguchi_nova` companion that packages this controller, a route helper, and
plugin-based auth is on the roadmap.)

## Resources

Beyond tools, a server can expose readable context as *resources*. A resource
provider is a module implementing `madoguchi_resource`:

```erlang
-module(doc_resources).
-behaviour(madoguchi_resource).
-export([list/0, templates/0, read/1]).

list() ->
    [#{uri => ~"mem://greeting", name => ~"greeting", mimeType => ~"text/plain"}].

templates() ->
    [#{uriTemplate => ~"mem://doc/{id}", name => ~"doc"}].

read(~"mem://greeting") -> {ok, [madoguchi_resource:text(~"mem://greeting", ~"hello")]};
read(_Uri) -> {error, not_found}.
```

List providers in the server definition under `resources`; the server then
answers `resources/list`, `resources/templates/list`, and `resources/read`, and
advertises the `resources` capability:

```erlang
Server = #{name => ~"calculator", version => ~"1.0.0",
           tools => [add_tool], resources => [doc_resources]}.
```

`templates/0` is optional. `read/1` returns `{ok, [contents()]}`,
`{error, not_found}`, or `{error, binary()}`; a crash is isolated to that read.

## Prompts

A server can also expose *prompts* - named, parameterised message templates a
client surfaces as slash commands. A prompt is a module implementing
`madoguchi_prompt`:

```erlang
-module(greeting_prompt).
-behaviour(madoguchi_prompt).
-export([name/0, description/0, arguments/0, get/1]).

name() -> ~"greeting".
description() -> ~"Greet someone by name.".

arguments() ->
    [#{name => ~"who", description => ~"Who to greet.", required => true}].

get(#{~"who" := Who}) ->
    {ok, [madoguchi_prompt:user(<<"Say hi to ", Who/binary>>)]}.
```

List prompts under `prompts`; the server answers `prompts/list` and
`prompts/get` and advertises the `prompts` capability:

```erlang
Server = #{name => ~"calculator", version => ~"1.0.0",
           tools => [add_tool], prompts => [greeting_prompt]}.
```

`arguments/0` is optional. `get/1` returns `{ok, [message()]}`,
`{ok, Description, [message()]}`, or `{error, binary()}`; build messages with
`madoguchi_prompt:user/1`, `assistant/1`, or `message/2`.

## Telling clients the tools changed

Clients fetch `tools/list` once and keep it. If your tool set can change
while they are connected (a hot code load, a deploy), turn on notifications:

```erlang
Server = #{
    name => ~"calculator",
    version => ~"1.0.0",
    tools => [add_tool],
    notifications => #{on_open => [~"notifications/tools/list_changed"]}
}.
```

Over HTTP the server now advertises `tools.listChanged`, and a client may
open an event stream with a GET on the endpoint (stdio has no stream, so it
does not advertise it). After a change:

```erlang
ok = madoguchi:tools_changed(~"calculator").
```

Every open stream in the group (by default the server's `name`) gets
`notifications/tools/list_changed`, and the client refetches the list.
`on_open` sends the same notification as each stream opens, so a client that
reconnects after a restart refetches too. `madoguchi:notify/2` sends any other
notification method.

Streams need the `madoguchi` application running (it owns the `pg` scope
they join); listing `madoguchi` in your app's `applications` starts it.
`start_http/2` takes `keepalive` (ms between keepalive comments, default
25000), `max_streams` (per group per node, default 100),
`max_streams_per_peer` (per peer address within a group, default 4; raise
it behind a proxy) and `max_stream_age` (ms before a stream ends and the client
reconnects, default one hour). Groups are cluster-wide, so if you host
several servers name them apart, for example `group => {myapp, ~"calculator"}`. If you mount the handler on
your own listener, set `reset_idle_timeout_on_send => true` in its protocol
options so keepalives hold a quiet stream open.

## Introspecting a running node

`madoguchi_beam` is an opt-in set of tools that lets a coding agent look
inside the node it is connected to: the node itself, supervision trees,
processes, recent logs, module docs and ETS tables. It is for development
nodes. Nothing here is registered unless you list it.

Serve it with `madoguchi_beam:start_http/2`:

```erlang
Server = #{name => ~"myapp-dev", version => ~"1.0.0", tools => madoguchi_beam:tools()},
{ok, _} = madoguchi_beam:start_http(Server, #{port => 4040}).
```

It is `madoguchi:start_http/2` with `ip` forced to `127.0.0.1`,
`allowed_hosts` forced to `loopback` and `allowed_origins` forced to `[]`,
whatever you pass. The Host check refuses a DNS-rebound request, and the
empty origin list rejects every request that carries an `Origin` header,
that is every request a browser makes. Command-line agents send no `Origin`
and are not affected.

Point Claude Code at the node with a `.mcp.json` in your project:

```json
{
  "mcpServers": {
    "myapp": {"type": "http", "url": "http://127.0.0.1:4040/mcp"}
  }
}
```

The tools:

| Tool | What it returns |
| --- | --- |
| `beam_node` | OTP release, ERTS version, uptime, memory, process/port/atom counts and limits, running applications |
| `beam_supervision_tree` | an application's supervision tree, at most 25 children per supervisor; supervisors with over 1000 children are counted, not listed |
| `beam_process_info` | one process: current function, status, message queue length (never the messages), memory, links, ancestors |
| `beam_recent_logs` | the newest log events from `madoguchi_beam_log_buffer` |
| `beam_module_info` | a module's exports and docs, or one function's docs |
| `beam_ets_tables` | ETS tables by memory, metadata only, never contents |

Every output is bounded: nested terms stop at a depth limit, collections at a
node budget, binaries at 512 bytes, the whole text at 16 KiB. Values under
keys that look sensitive (`password`, `secret`, `token`, `cookie`,
`session`, ...) print as `'[redacted]'`, and so does the node's distribution
cookie wherever it appears; add your own keys with
`{madoguchi, [{beam_redact, [~"iban"]}]}`. Redaction matches keys, so a secret
held in a record field or a plain string can still show.

`beam_recent_logs` reads a ring buffer you start in your own supervision
tree:

```erlang
madoguchi_beam_log_buffer:child_spec(#{size => 500, level => info})
```

Its ETS table is public, so any process on the node can read the captured
events. Log output and process state are prefixed with a line telling the
agent they are untrusted data: a log line can carry text an attacker wrote.

### `beam_process_state`

`madoguchi_beam:tools(#{state => true})` adds `beam_process_state`, the state
of an OTP process. It reads `sys:get_status/2` and returns only the `State`
section, so a `format_status/1` callback that hides fields keeps them hidden.
It reads only `proc_lib` processes, and refuses the ones that hold node
credentials or configuration (`auth`, `net_kernel`, `init`,
`application_controller`, `logger` and a few more).

### `beam_eval`

`beam_eval` evaluates Erlang expressions on the node and returns the value
and anything printed. It runs arbitrary code, so it is off twice over. List
it, and enable it in a config file that only a development profile loads:

```erlang
tools => madoguchi_beam:tools(#{eval => madoguchi_beam:eval_enabled()})
```

```erlang
%% rebar.config
{profiles, [{dev, [{shell, [{config, "config/dev.config"}]}]}]}.

%% config/dev.config
[{madoguchi, [{beam_eval, true}]}].
```

Without both, it answers with an error. Each call is logged at `notice` with
the code's size and hash, runs in a fresh process with a heap cap and a
timeout (default 5 s, at most 30 s), and its output goes back to the agent,
never to the node's stdout. Processes the code spawns outlive the call.

Two more rules for a server that lists it:

- Prefer the stdio transport. Let the client launch the dev node and talk to
  it over stdin/stdout (`madoguchi_stdio:start_link/1` in your dev
  supervision tree, with logs on stderr and nothing else printing to stdout),
  so no socket exists that anything
  else could reach.
- Never allow-list it in the client. In Claude Code, keep
  `mcp__myapp__beam_eval` out of `permissions.allow`, so every call asks you
  first.

Over HTTP, `beam_eval` is safe only on a single-user machine: any local
process can reach a loopback port. Anything wider needs request
authentication, which madoguchi does not have yet.

## Calling it

Any MCP client speaks the same protocol. A raw `tools/call` over HTTP:

```bash
curl -s http://localhost:8080/mcp \
  -H 'content-type: application/json' \
  -d '{"jsonrpc":"2.0","id":1,"method":"tools/call",
       "params":{"name":"add","arguments":{"a":2,"b":3}}}'
# => {"jsonrpc":"2.0","id":1,"result":{"content":[{"type":"text","text":"5"}],"isError":false}}
```

## Testing without a socket

Because `dispatch/2` is pure, you test the protocol by feeding it messages - no
listener required:

```erlang
{reply, #{result := #{tools := Tools}}} =
    madoguchi:dispatch(#{~"jsonrpc" => ~"2.0", ~"id" => 1, ~"method" => ~"tools/list"}, Server).
```
