-module(madoguchi).
-moduledoc """
An MCP server framework for the BEAM. Define tools as modules implementing
`m:madoguchi_tool`, collect them in a server definition, and serve them over the
Model Context Protocol (Streamable HTTP or stdio, JSON-RPC 2.0, protocol
`2025-11-25`, negotiating `2025-06-18` for older clients).

```erlang
Server = #{name => ~"weather", version => ~"1.0.0", tools => [weather_tool]},
{ok, _} = madoguchi:start_http(Server, #{port => 8080}).
```

`dispatch/2` is the transport-agnostic seam: the bundled Cowboy handler, a Nova
controller, or a test all call it with a decoded or raw JSON-RPC message.

A server with `notifications` set also serves a GET event stream on its HTTP
endpoint; `notify/2` and `tools_changed/1` send a notification to every client
holding one open, for example after a code load changes the tool list.
""".

-export([dispatch/2, start_http/1, start_http/2, stop_http/1]).
-export([notify/2, tools_changed/1, scope/0, stream_opts/1]).

-export_type([server/0, http_opts/0, notifications/0]).

-doc """
A server definition: its `name` and `version`, the tool modules it serves, and
optional resource providers, prompts, display `title`, `icons` and
`notifications` settings.
""".
-type server() :: #{
    name := binary(),
    version := binary(),
    tools := [module()],
    resources => [module()],
    prompts => [module()],
    title => binary(),
    icons => [madoguchi_tool:icon()],
    notifications => notifications()
}.

-doc """
Server-to-client notifications over HTTP. `group` names the set of streams
`notify/2` reaches (default: the server's `name`); `on_open` lists methods
sent to each stream as soon as it opens, such as
`~"notifications/tools/list_changed"` so a client that reconnects after a
restart refetches the tool list.
""".
-type notifications() :: #{group => term(), on_open => [binary()]}.

-doc "Listener options for `start_http/2`; see that function for each option and its default.".
-type http_opts() :: #{
    port => inet:port_number(),
    ip => inet:ip_address(),
    path => iodata(),
    ref => ranch:ref(),
    allowed_origins => same_host | any | [binary()],
    allowed_hosts => loopback | any | [binary()],
    keepalive => pos_integer(),
    max_streams => pos_integer(),
    max_streams_per_peer => pos_integer(),
    max_stream_age => pos_integer()
}.

-doc """
Route a JSON-RPC message against a server definition. Accepts a raw JSON binary
(decoded here) or an already-decoded map. Returns `{reply, Response}` to send
back, or `noreply` for a notification.

```erlang
1> madoguchi:dispatch(<<"not json">>, #{name => <<"demo">>, version => <<"1.0.0">>, tools => []}).
{reply,#{error =>
             #{code => -32700,message => <<"Parse error">>},
         id => null,jsonrpc => <<"2.0">>}}
```
""".
-spec dispatch(binary() | map(), server()) -> {reply, map()} | noreply.
dispatch(Body, Server) when is_binary(Body) ->
    try json:decode(Body) of
        Msg when is_map(Msg) -> madoguchi_dispatch:handle(Msg, Server);
        _ -> {reply, error_response(null, -32600, ~"Invalid Request")}
    catch
        _:_ -> {reply, error_response(null, -32700, ~"Parse error")}
    end;
dispatch(Msg, Server) when is_map(Msg) ->
    madoguchi_dispatch:handle(Msg, Server).

-doc "Start a Cowboy listener serving the MCP endpoint with default options.".
-spec start_http(server()) -> {ok, pid()} | {error, term()}.
start_http(Server) ->
    start_http(Server, #{}).

-doc """
Start a Cowboy listener serving the MCP endpoint. Options:

- `port` (default `8080`)
- `ip` (default `{127, 0, 0, 1}`) - the bind address. Defaults to loopback so a
  local MCP server is not exposed on every interface; set `{0, 0, 0, 0}` to bind
  all interfaces.
- `path` (default `"/mcp"`)
- `ref` (listener name, default `madoguchi_http`)
- `allowed_origins` (default `same_host`) - checks a browser's `Origin`
  header; `same_host`, `any`, or an explicit list of allowed origins.
- `allowed_hosts` - DNS-rebinding protection: the `Host` header must name one
  of these, or the request gets `421`. `loopback` (`localhost`, `127.0.0.1`,
  `[::1]`), `any`, or an explicit list of host names (no port). Defaults to
  `loopback` when `ip` is a loopback address and `any` otherwise; a server
  exposed on a network should list the names it is reached by.
- `keepalive` (default `25000`, at least `1000`) - milliseconds between
  keepalive comments on an idle notification stream.
- `max_streams` (default `100`) - notification streams one group may hold open
  on this node; a GET beyond it gets `503`.
- `max_streams_per_peer` (default `4`) - streams one peer address may hold in
  a group on this node. Behind a proxy every client shares the proxy's
  address: raise it there, and limit per client at the proxy.
- `max_stream_age` (default `3600000`) - milliseconds before a stream is
  ended; the client reconnects. Keep it at or under the lifetime of whatever
  authenticated the request, since a stream is authorised once, when it opens.

An invalid stream option makes `start_http/2` return
`{error, {bad_option, Name}}`.

The listener resets its idle timeout when it sends, so keepalives hold an
otherwise silent notification stream open.
""".
-spec start_http(server(), http_opts()) -> {ok, pid()} | {error, term()}.
start_http(Server, Opts) ->
    case stream_opts(Opts) of
        {ok, _} -> serve(Server, Opts);
        {error, Name} -> {error, {bad_option, Name}}
    end.

serve(Server, Opts) ->
    Port = maps:get(port, Opts, 8080),
    Ip = maps:get(ip, Opts, {127, 0, 0, 1}),
    Path = maps:get(path, Opts, "/mcp"),
    Ref = maps:get(ref, Opts, madoguchi_http),
    Hosts = maps:get(allowed_hosts, Opts, default_hosts(Ip)),
    State = {Server, Opts#{allowed_hosts => Hosts}},
    Dispatch = cowboy_router:compile([{'_', [{Path, madoguchi_http_handler, State}]}]),
    cowboy:start_clear(
        Ref,
        [{port, Port}, {ip, Ip}],
        #{env => #{dispatch => Dispatch}, reset_idle_timeout_on_send => true}
    ).

default_hosts({127, _, _, _}) -> loopback;
default_hosts({0, 0, 0, 0, 0, 0, 0, 1}) -> loopback;
default_hosts(_Ip) -> any.

-doc "Stop a listener started by `start_http/1,2`.".
-spec stop_http(ranch:ref()) -> ok | {error, not_found}.
stop_http(Ref) ->
    cowboy:stop_listener(Ref).

-doc """
Send the JSON-RPC notification `Method` to every open notification stream in
`Group`, on every connected node.
""".
-spec notify(term(), binary()) -> ok.
notify(Group, Method) ->
    Data = iolist_to_binary(json:encode(#{jsonrpc => ~"2.0", method => Method})),
    _ = [Pid ! {madoguchi_notify, Data} || Pid <- pg:get_members(scope(), {stream, Group})],
    ok.

-doc "Tell every client streaming from `Group` that the tool list changed.".
-spec tools_changed(term()) -> ok.
tools_changed(Group) ->
    notify(Group, ~"notifications/tools/list_changed").

-doc false.
-spec stream_opts(map()) ->
    {ok, #{
        keepalive := pos_integer(),
        max_streams := pos_integer(),
        max_streams_per_peer := pos_integer(),
        max_stream_age := pos_integer()
    }}
    | {error, atom()}.
stream_opts(Opts) ->
    maybe
        {ok, Keepalive} ?= at_least(Opts, keepalive, 25000, 1000),
        {ok, Max} ?= at_least(Opts, max_streams, 100, 1),
        {ok, PerPeer} ?= at_least(Opts, max_streams_per_peer, 4, 1),
        {ok, Age} ?= at_least(Opts, max_stream_age, 3600000, 1),
        {ok, #{
            keepalive => Keepalive,
            max_streams => Max,
            max_streams_per_peer => PerPeer,
            max_stream_age => Age
        }}
    else
        {error, Name} -> {error, Name}
    end.

-spec at_least(map(), atom(), pos_integer(), pos_integer()) ->
    {ok, pos_integer()} | {error, atom()}.
at_least(Opts, Name, Default, Min) ->
    case maps:get(Name, Opts, Default) of
        Value when is_integer(Value), Value >= Min -> {ok, Value};
        _ -> {error, Name}
    end.

-doc """
The `pg` scope madoguchi's application runs for notification streams.

```erlang
1> madoguchi:scope().
madoguchi_pg
```
""".
-spec scope() -> atom().
scope() ->
    madoguchi_pg.

error_response(Id, Code, Message) ->
    #{jsonrpc => ~"2.0", id => Id, error => #{code => Code, message => Message}}.
