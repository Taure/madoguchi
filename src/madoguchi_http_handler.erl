-module(madoguchi_http_handler).
-moduledoc """
Cowboy request handler for the MCP Streamable HTTP transport. Mount it on a
route with the server definition as the handler state:

```erlang
{"/mcp", madoguchi_http_handler, Server}
```

POST reads the JSON-RPC body, calls `madoguchi:dispatch/2`, and replies
`200 application/json` with the response or `202` for a notification.

GET opens a server-to-client event stream when the server sets
`notifications` (see `t:madoguchi:notifications/0`): the request must accept
`text/event-stream`, and the stream then carries every notification
`madoguchi:notify/2` sends to its group, plus a keepalive comment when idle.
The stream lasts until the client disconnects. Each node holds at most
`max_streams` open; beyond that a GET gets `503`. Without `notifications`,
and for any other method, the answer is `405`.

A route mounted by hand on a listener of its own must set
`reset_idle_timeout_on_send => true` (or a long `idle_timeout`) in the
listener's protocol options, or the listener closes a quiet stream.

The handler enforces the spec's interop and security MUSTs before dispatching:

- **Origin validation** (DNS-rebinding protection): when an `Origin` header is
  present it must be allowed. By default only same-host origins are accepted;
  configure `allowed_origins` to permit others. A rejected origin gets `403`.
- **`Accept`**: a POST carrying a JSON-RPC request must accept
  `application/json`; otherwise `406`.
- **`MCP-Protocol-Version`**: on any request other than `initialize`, a present
  header must name a version this server speaks; otherwise `400`.

These checks live in the transport, not the pure dispatcher, because they are
HTTP-header concerns.
""".
-behaviour(cowboy_handler).

-include_lib("kernel/include/logger.hrl").

-export([init/2]).

-type state() :: madoguchi:server() | {madoguchi:server(), madoguchi:http_opts()}.

-spec init(cowboy_req:req(), state()) -> {ok, cowboy_req:req(), state()}.
init(Req0, State) ->
    {Server, Opts} = unpack(State),
    Req =
        case cowboy_req:method(Req0) of
            ~"POST" -> guarded_post(Req0, Server, Opts);
            ~"GET" when is_map_key(notifications, Server) -> guarded_get(Req0, Server, Opts);
            _ -> cowboy_req:reply(405, #{~"allow" => allowed(Server)}, ~"", Req0)
        end,
    {ok, Req, State}.

allowed(#{notifications := _}) -> ~"GET, POST";
allowed(_Server) -> ~"POST".

unpack({Server, Opts}) when is_map(Server), is_map(Opts) -> {Server, Opts};
unpack(Server) when is_map(Server) -> {Server, #{}}.

guarded_post(Req0, Server, Opts) ->
    case run_checks(Req0, Opts) of
        ok -> handle_post(Req0, Server);
        {error, Code, Message} -> reject(Code, Message, Req0)
    end.

run_checks(Req, Opts) ->
    case check_origin(Req, Opts) of
        ok ->
            case check_accept(Req) of
                ok -> check_protocol_version(Req);
                Error -> Error
            end;
        Error ->
            Error
    end.

guarded_get(Req0, Server, Opts) ->
    case get_checks(Req0, Opts) of
        ok -> open_stream(Req0, Server, Opts);
        {error, Code, Message} -> reject(Code, Message, Req0)
    end.

get_checks(Req, Opts) ->
    case check_origin(Req, Opts) of
        ok ->
            case check_event_stream(Req) of
                ok -> check_protocol_version(Req);
                Error -> Error
            end;
        Error ->
            Error
    end.

check_event_stream(Req) ->
    case binary:match(lower(cowboy_req:header(~"accept", Req)), ~"text/event-stream") of
        nomatch -> {error, 406, ~"Not Acceptable: client must accept text/event-stream"};
        _ -> ok
    end.

open_stream(Req0, Server, Opts) ->
    Scope = madoguchi:scope(),
    Max = maps:get(max_streams, Opts, 100),
    case whereis(Scope) of
        undefined ->
            ?LOG_ERROR(#{event => mcp_stream_scope_down, scope => Scope}),
            reject(503, ~"Notifications unavailable", Req0);
        _ ->
            case length(pg:get_local_members(Scope, streams)) >= Max of
                true ->
                    ?LOG_WARNING(#{event => mcp_stream_limit, max_streams => Max}),
                    reject(503, ~"Too many open streams", Req0);
                false ->
                    stream(Req0, Server, Opts)
            end
    end.

-spec stream(cowboy_req:req(), madoguchi:server(), madoguchi:http_opts()) -> no_return().
stream(Req0, #{notifications := Notifications} = Server, Opts) ->
    Scope = madoguchi:scope(),
    Group = maps:get(group, Notifications, maps:get(name, Server)),
    ok = pg:join(Scope, streams, self()),
    ok = pg:join(Scope, {stream, Group}, self()),
    Req = cowboy_req:stream_reply(
        200, #{~"content-type" => ~"text/event-stream", ~"cache-control" => ~"no-cache"}, Req0
    ),
    _ = [
        ok = cowboy_req:stream_body(
            event(json:encode(#{jsonrpc => ~"2.0", method => Method})), nofin, Req
        )
     || Method <- maps:get(on_open, Notifications, [])
    ],
    listen(Req, maps:get(keepalive, Opts, 25000)).

-spec listen(cowboy_req:req(), pos_integer()) -> no_return().
listen(Req, Keepalive) ->
    receive
        {madoguchi_notify, Data} when is_binary(Data) ->
            ok = cowboy_req:stream_body(event(Data), nofin, Req)
    after Keepalive ->
        ok = cowboy_req:stream_body(~": keepalive\n\n", nofin, Req)
    end,
    listen(Req, Keepalive).

event(Data) ->
    [~"event: message\ndata: ", Data, ~"\n\n"].

check_origin(Req, Opts) ->
    case cowboy_req:header(~"origin", Req) of
        undefined ->
            ok;
        Origin ->
            case origin_allowed(Origin, Req, Opts) of
                true ->
                    ok;
                false ->
                    ?LOG_WARNING(#{event => mcp_origin_rejected, origin => Origin}),
                    {error, 403, ~"Forbidden origin"}
            end
    end.

origin_allowed(Origin, Req, Opts) ->
    case maps:get(allowed_origins, Opts, same_host) of
        any -> true;
        same_host -> same_host_origin(Origin, Req);
        Allowed when is_list(Allowed) -> lists:member(Origin, Allowed)
    end.

same_host_origin(Origin, Req) ->
    OriginHost = origin_host(Origin),
    OriginHost =/= error andalso OriginHost =:= cowboy_req:host(Req).

origin_host(Origin) ->
    case uri_string:parse(Origin) of
        #{host := Host} -> Host;
        _ -> error
    end.

check_accept(Req) ->
    case cowboy_req:header(~"accept", Req) of
        undefined ->
            ok;
        Accept ->
            case accepts_json(Accept) of
                true -> ok;
                false -> {error, 406, ~"Not Acceptable: client must accept application/json"}
            end
    end.

accepts_json(Accept) ->
    Lower = lower(Accept),
    binary:match(Lower, ~"application/json") =/= nomatch orelse
        binary:match(Lower, ~"*/*") =/= nomatch orelse
        binary:match(Lower, ~"application/*") =/= nomatch.

-spec lower(binary() | undefined) -> binary().
lower(undefined) ->
    ~"";
lower(Text) ->
    case string:lowercase(Text) of
        Lower when is_binary(Lower) -> Lower
    end.

check_protocol_version(Req) ->
    case cowboy_req:header(~"mcp-protocol-version", Req) of
        undefined ->
            ok;
        Version ->
            case lists:member(Version, madoguchi_dispatch:supported_versions()) of
                true ->
                    ok;
                false ->
                    ?LOG_WARNING(#{event => mcp_unsupported_protocol_version, version => Version}),
                    {error, 400, ~"Unsupported MCP-Protocol-Version"}
            end
    end.

reject(Code, Message, Req) ->
    Body = json:encode(#{
        jsonrpc => ~"2.0",
        id => null,
        error => #{code => -32600, message => Message}
    }),
    cowboy_req:reply(Code, #{~"content-type" => ~"application/json"}, Body, Req).

handle_post(Req0, Server) ->
    {ok, Body, Req1} = cowboy_req:read_body(Req0),
    case madoguchi:dispatch(Body, Server) of
        {reply, Response} ->
            cowboy_req:reply(
                200, #{~"content-type" => ~"application/json"}, json:encode(Response), Req1
            );
        noreply ->
            cowboy_req:reply(202, #{}, ~"", Req1)
    end.
