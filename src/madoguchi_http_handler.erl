-module(madoguchi_http_handler).
-moduledoc """
Cowboy request handler for the MCP Streamable HTTP transport. Mount it on a
route with the server definition as the handler state:

```erlang
{"/mcp", madoguchi_http_handler, Server}
```

POST reads the JSON-RPC body, calls `madoguchi:dispatch/2`, and replies
`200 application/json` with the response or `202` for a notification. Other
methods get `405`.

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
            _ -> cowboy_req:reply(405, #{~"allow" => ~"POST"}, ~"", Req0)
        end,
    {ok, Req, State}.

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
            ?LOG_WARNING(#{event => mcp_host_rejected, host => clip(Host)}),
            {error, 421, ~"Misdirected Request"}
    end.

host_allowed(_Host, any) -> true;
host_allowed(Host, loopback) -> lists:member(Host, [~"localhost", ~"127.0.0.1", ~"[::1]", ~"::1"]);
host_allowed(Host, Allowed) when is_list(Allowed) -> lists:member(Host, [lower(A) || A <- Allowed]).

clip(Text) when byte_size(Text) > 256 -> binary:part(Text, 0, 256);
clip(Text) -> Text.

-spec lower(binary()) -> binary().
lower(Text) ->
    case string:lowercase(Text) of
        Lower when is_binary(Lower) -> Lower
    end.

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
