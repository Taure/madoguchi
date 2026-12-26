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
The stream lasts until the client disconnects or `max_stream_age` passes.
Per node a group holds at most `max_streams` open, and one peer address at
most `max_streams_per_peer` of those; beyond either a GET gets `503`.
Without `notifications`, and for any other method, the answer is `405`.

A stream ignores every message but a notification and the `DOWN` of its own
monitors. To end a group's streams early (to revoke access, say), exit their
processes: `[exit(P, shutdown) || P <- pg:get_members(madoguchi:scope(),
{stream, Group})]`.

A route mounted by hand on a listener of its own must set
`reset_idle_timeout_on_send => true` (or a long `idle_timeout`) in the
listener's protocol options, or the listener closes a quiet stream.

The handler enforces the spec's interop and security MUSTs before dispatching:

- **Host validation** (DNS-rebinding protection): the `Host` header must
  name an allowed host (`allowed_hosts`: `loopback`, the default for a route
  mounted by hand, `any`, or a list). A rebound name such as
  `evil.example` pointing at `127.0.0.1` gets `421`. This check runs first:
  under rebinding the `Origin` and `Host` headers name the same attacker
  host, so comparing them proves nothing.
- **Origin validation**: when an `Origin` header is present it must be
  allowed. By default only same-host origins are accepted; configure
  `allowed_origins` to permit others. A rejected origin gets `403`.
- **`Accept`**: a POST carrying a JSON-RPC request must accept
  `application/json`; otherwise `406`.
- **`MCP-Protocol-Version`**: on any request other than `initialize`, a present
  header must name a version this server speaks; otherwise `400`.

These checks live in the transport, not the pure dispatcher, because they are
HTTP-header concerns.

Rejected origins and protocol versions, a bad stream option and a missing
`pg` scope are each logged at most once per interval, with `suppressed`
counting those held back since the last report. That count arrives with
the next report of the same kind, however much later.
""".
-behaviour(cowboy_handler).

-include_lib("kernel/include/logger.hrl").

-export([init/2, listen/3]).

-on_load(counters/0).

-define(LOG_INTERVAL, 10000).
-define(LIMITED, [bad_option, scope_down, host_rejected, origin_rejected, bad_version]).

-doc "The handler state: a server definition, or one paired with its listener options.".
-type state() :: madoguchi:server() | {madoguchi:server(), madoguchi:http_opts()}.
-type stream() :: #{
    keepalive := pos_integer(), deadline := integer(), refs := #{reference() => pid()}
}.

-doc """
Cowboy handler callback: serve one request against the server definition, or
`{Server, Opts}` with the listener options of `madoguchi:start_http/2`. A route
module may wrap it, to authenticate first, say.
""".
-spec init(cowboy_req:req(), state()) -> {ok, cowboy_req:req(), state()}.
init(Req0, State) ->
    {Server, Opts} = unpack(State),
    case cowboy_req:method(Req0) of
        ~"POST" ->
            {ok, guarded_post(Req0, Server, Opts), State};
        ~"GET" when is_map_key(notifications, Server) ->
            guarded_get(Req0, Server, Opts, State);
        _ ->
            {ok, cowboy_req:reply(405, #{~"allow" => allowed(Server)}, ~"", Req0), State}
    end.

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
    case check_host(Req, Opts) of
        ok ->
            case check_origin(Req, Opts) of
                ok ->
                    case check_accept(Req) of
                        ok -> check_protocol_version(Req);
                        Error -> Error
                    end;
                Error ->
                    Error
            end;
        Error ->
            Error
    end.

check_host(Req, Opts) ->
    Host = lower(cowboy_req:host(Req)),
    case host_allowed(Host, maps:get(allowed_hosts, Opts, loopback)) of
        true ->
            ok;
        false ->
            log_limited(host_rejected, warning, #{event => mcp_host_rejected, host => clip(Host)}),
            {error, 421, ~"Misdirected Request"}
    end.

host_allowed(_Host, any) -> true;
host_allowed(Host, loopback) -> lists:member(Host, [~"localhost", ~"127.0.0.1", ~"[::1]", ~"::1"]);
host_allowed(Host, Allowed) when is_list(Allowed) -> lists:member(Host, [lower(A) || A <- Allowed]).

guarded_get(Req0, Server, Opts, State) ->
    case get_checks(Req0, Opts) of
        ok -> open_stream(Req0, Server, Opts, State);
        {error, Code, Message} -> {ok, reject(Code, Message, Req0), State}
    end.

get_checks(Req, Opts) ->
    case check_host(Req, Opts) of
        ok ->
            case check_origin(Req, Opts) of
                ok ->
                    case check_event_stream(Req) of
                        ok -> check_protocol_version(Req);
                        Error -> Error
                    end;
                Error ->
                    Error
            end;
        Error ->
            Error
    end.

check_event_stream(Req) ->
    case binary:match(lower(cowboy_req:header(~"accept", Req)), ~"text/event-stream") of
        nomatch -> {error, 406, ~"Not Acceptable: client must accept text/event-stream"};
        _ -> ok
    end.

open_stream(Req0, #{notifications := Notifications} = Server, Opts, State) ->
    case madoguchi:stream_opts(Opts) of
        {ok, Limits} ->
            Group = maps:get(group, Notifications, maps:get(name, Server)),
            {Peer, _} = cowboy_req:peer(Req0),
            Wanted = [
                {{streams, Group}, maps:get(max_streams, Limits)},
                {{peer, Group, Peer}, maps:get(max_streams_per_peer, Limits)}
            ],
            case acquire(Wanted) of
                {ok, Deps} -> stream(Req0, Notifications, Group, Limits, Deps, State);
                full -> {ok, reject(503, ~"Too many open streams", Req0), State};
                down -> {ok, reject(503, ~"Notifications unavailable", Req0), State}
            end;
        {error, Bad} ->
            log_limited(bad_option, error, #{event => mcp_stream_bad_option, option => Bad}),
            {ok, reject(500, ~"Notifications misconfigured", Req0), State}
    end.

acquire(Wanted) ->
    case {whereis(madoguchi_slots), whereis(madoguchi:scope())} of
        {Slots, Scope} when is_pid(Slots), is_pid(Scope) ->
            try madoguchi_slots:acquire(Wanted) of
                ok -> {ok, [Slots, Scope]};
                full -> full
            catch
                exit:_ -> down
            end;
        _ ->
            log_limited(scope_down, error, #{event => mcp_stream_scope_down}),
            down
    end.

stream(Req0, Notifications, Group, #{keepalive := Keepalive, max_stream_age := Age}, Deps, State) ->
    Refs = #{erlang:monitor(process, Pid) => Pid || Pid <- Deps},
    ok = pg:join(madoguchi:scope(), {stream, Group}, self()),
    Req = cowboy_req:stream_reply(
        200, #{~"content-type" => ~"text/event-stream", ~"cache-control" => ~"no-cache"}, Req0
    ),
    _ = [
        ok = send(iolist_to_binary(json:encode(#{jsonrpc => ~"2.0", method => Method})), Req)
     || Method <- maps:get(on_open, Notifications, [])
    ],
    Stream = #{
        keepalive => Keepalive,
        deadline => erlang:monotonic_time(millisecond) + Age,
        refs => Refs
    },
    ?MODULE:listen(Req, Stream, State).

-doc false.
-spec listen
    (cowboy_req:req(), stream(), State) -> {ok, cowboy_req:req(), State};
    (cowboy_req:req(), pos_integer(), integer()) -> cowboy_req:req().
listen(Req, Keepalive, _Deadline) when is_integer(Keepalive) ->
    ok = cowboy_req:stream_body(~"", fin, Req),
    Req;
listen(Req, #{keepalive := Keepalive, deadline := Deadline, refs := Refs} = Stream, State) ->
    case Deadline - erlang:monotonic_time(millisecond) of
        Left when Left =< 0 ->
            finish(Req, State);
        Left ->
            receive
                {madoguchi_notify, Data} when is_binary(Data) ->
                    ok = send(Data, Req),
                    ?MODULE:listen(Req, Stream, State);
                {'DOWN', Ref, process, _Pid, _Reason} when is_map_key(Ref, Refs) ->
                    finish(Req, State);
                _Other ->
                    ?MODULE:listen(Req, Stream, State)
            after min(Keepalive, Left) ->
                ok =
                    case Left > Keepalive of
                        true -> cowboy_req:stream_body(~": keepalive\n\n", nofin, Req);
                        false -> ok
                    end,
                ?MODULE:listen(Req, Stream, State)
            end
    end.

finish(Req, State) ->
    ok = cowboy_req:stream_body(~"", fin, Req),
    {ok, Req, State}.

send(Data, Req) ->
    case binary:match(Data, [~"\r", ~"\n"]) of
        nomatch -> cowboy_req:stream_events(#{event => ~"message", data => Data}, nofin, Req);
        _ -> ok
    end.

log_limited(Key, Level, Report) ->
    Counter = counter(Key),
    Now = erlang:monotonic_time(millisecond),
    Last = atomics:get(Counter, 1),
    case
        Now - Last >= ?LOG_INTERVAL andalso atomics:compare_exchange(Counter, 1, Last, Now) =:= ok
    of
        true ->
            ?LOG(Level, Report#{suppressed => atomics:exchange(Counter, 2, 0)});
        false ->
            atomics:add(Counter, 2, 1)
    end.

counter(Key) ->
    persistent_term:get({?MODULE, Key}).

counters() ->
    Start = erlang:monotonic_time(millisecond) - ?LOG_INTERVAL,
    lists:foreach(
        fun(Key) ->
            Counter = atomics:new(2, [{signed, true}]),
            ok = atomics:put(Counter, 1, Start),
            ok = persistent_term:put({?MODULE, Key}, Counter)
        end,
        ?LIMITED
    ).

check_origin(Req, Opts) ->
    case cowboy_req:header(~"origin", Req) of
        undefined ->
            ok;
        Origin ->
            case origin_allowed(Origin, Req, Opts) of
                true ->
                    ok;
                false ->
                    log_limited(origin_rejected, warning, #{
                        event => mcp_origin_rejected, origin => clip(Origin)
                    }),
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

clip(Text) when byte_size(Text) > 256 -> binary:part(Text, 0, 256);
clip(Text) -> Text.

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
                    log_limited(bad_version, warning, #{
                        event => mcp_unsupported_protocol_version, version => clip(Version)
                    }),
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
