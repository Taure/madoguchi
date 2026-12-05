-module(madoguchi_notify_tests).
-include_lib("eunit/include/eunit.hrl").

-define(REF, madoguchi_test_notify).
-define(GROUP, ~"notify-test").

server() ->
    #{
        name => ~"notify-test",
        version => ~"1.0.0",
        tools => [echo_tool],
        notifications => #{on_open => [~"notifications/tools/list_changed"]}
    }.

notify_test_() ->
    {setup, fun setup/0, fun cleanup/1, fun(Port) ->
        [
            ?_test(capability_advertised(Port)),
            ?_test(stream_carries_notifications(Port)),
            ?_test(stream_needs_event_stream_accept(Port)),
            ?_test(stream_checks_origin(Port)),
            ?_test(streams_are_capped(Port))
        ]
    end}.

setup() ->
    {ok, _} = application:ensure_all_started([madoguchi, inets]),
    {ok, _} = madoguchi:start_http(server(), #{
        port => 0, ref => ?REF, keepalive => 100, max_streams => 2
    }),
    ranch:get_port(?REF).

cleanup(_Port) ->
    ok = madoguchi:stop_http(?REF).

capability_advertised(Port) ->
    Url = "http://127.0.0.1:" ++ integer_to_list(Port) ++ "/mcp",
    Body = json:encode(#{~"jsonrpc" => ~"2.0", ~"id" => 1, ~"method" => ~"initialize"}),
    {ok, {{_, 200, _}, _, Resp}} =
        httpc:request(post, {Url, [], "application/json", Body}, [], [{body_format, binary}]),
    ?assertMatch(
        #{~"result" := #{~"capabilities" := #{~"tools" := #{~"listChanged" := true}}}},
        decode(Resp)
    ).

decode(Body) when is_binary(Body) ->
    json:decode(Body).

stream_carries_notifications(Port) ->
    Sock = open(Port, []),
    {ok, B1} = until(Sock, ~"200 OK", ~""),
    {ok, B2} = until(Sock, ~"notifications/tools/list_changed", B1),
    ok = members(1),
    ok = madoguchi:notify(?GROUP, ~"notifications/resources/list_changed"),
    {ok, B3} = until(Sock, ~"notifications/resources/list_changed", B2),
    ok = madoguchi:tools_changed(?GROUP),
    {ok, B4} = until(Sock, ~"notifications/tools/list_changed", B3),
    ?assertMatch({ok, _}, until(Sock, ~": keepalive", B4)),
    ok = gen_tcp:close(Sock),
    ok = members(0).

stream_needs_event_stream_accept(Port) ->
    Sock = open(Port, [], "application/json"),
    ?assertMatch({ok, _}, until(Sock, ~"406")),
    gen_tcp:close(Sock).

stream_checks_origin(Port) ->
    Sock = open(Port, ["Origin: http://evil.example.com\r\n"]),
    ?assertMatch({ok, _}, until(Sock, ~"403")),
    gen_tcp:close(Sock).

streams_are_capped(Port) ->
    Open = [open(Port, []) || _ <- [1, 2]],
    ok = members(2),
    Third = open(Port, []),
    ?assertMatch({ok, _}, until(Third, ~"503")),
    [gen_tcp:close(S) || S <- [Third | Open]],
    ok = members(0).

open(Port, Headers) ->
    open(Port, Headers, "text/event-stream").

open(Port, Headers, Accept) ->
    {ok, Sock} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}]),
    ok = gen_tcp:send(Sock, [
        "GET /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nAccept: ",
        Accept,
        "\r\n",
        Headers,
        "\r\n"
    ]),
    Sock.

until(Sock, Pattern) ->
    until(Sock, Pattern, ~"").

until(Sock, Pattern, Acc) ->
    case binary:match(Acc, Pattern) of
        nomatch ->
            case gen_tcp:recv(Sock, 0, 2000) of
                {ok, Data} when is_binary(Data) ->
                    until(Sock, Pattern, <<Acc/binary, Data/binary>>);
                {error, _} = Error ->
                    Error
            end;
        {At, Len} ->
            {ok, binary:part(Acc, At + Len, byte_size(Acc) - At - Len)}
    end.

members(N) ->
    members(N, 100).

members(N, 0) ->
    {members, N, length(pg:get_local_members(madoguchi:scope(), streams))};
members(N, Tries) ->
    case length(pg:get_local_members(madoguchi:scope(), streams)) of
        N ->
            ok;
        _ ->
            timer:sleep(20),
            members(N, Tries - 1)
    end.
