-module(madoguchi_notify_tests).
-include_lib("eunit/include/eunit.hrl").

-define(A, madoguchi_test_notify_a).
-define(B, madoguchi_test_notify_b).
-define(C, madoguchi_test_notify_c).
-define(D, madoguchi_test_notify_d).
-define(HANDLER, madoguchi_http_handler).

server(Name) ->
    #{
        name => Name,
        version => ~"1.0.0",
        tools => [echo_tool],
        notifications => #{on_open => [~"notifications/tools/list_changed"]}
    }.

notify_test_() ->
    {setup, fun setup/0, fun cleanup/1, fun(Ports) ->
        [
            ?_test(capability_advertised(Ports)),
            ?_test(stream_carries_notifications(Ports)),
            ?_test(stream_needs_event_stream_accept(Ports)),
            ?_test(stream_checks_origin(Ports)),
            {timeout, 30, ?_test(cap_holds_under_burst(Ports))},
            ?_test(peer_is_capped(Ports)),
            ?_test(stream_ends_at_max_age(Ports)),
            ?_test(custom_group_routes(Ports)),
            {timeout, 30, ?_test(survives_two_code_loads(Ports))},
            {timeout, 30, ?_test(streams_end_when_slots_restart(Ports))},
            ?_test(bad_options_refused())
        ]
    end}.

setup() ->
    {ok, _} = application:ensure_all_started([madoguchi, inets]),
    {ok, _} = madoguchi:start_http(server(~"notify-a"), #{
        port => 0, ref => ?A, keepalive => 1000, max_streams => 10, max_streams_per_peer => 1000
    }),
    {ok, _} = madoguchi:start_http(server(~"notify-b"), #{
        port => 0, ref => ?B, max_streams_per_peer => 2
    }),
    {ok, _} = madoguchi:start_http(server(~"notify-c"), #{
        port => 0, ref => ?C, max_stream_age => 300
    }),
    Custom = (server(~"notify-d"))#{notifications => #{group => {test, custom}}},
    {ok, _} = madoguchi:start_http(Custom, #{port => 0, ref => ?D}),
    #{
        a => ranch:get_port(?A),
        b => ranch:get_port(?B),
        c => ranch:get_port(?C),
        d => ranch:get_port(?D)
    }.

cleanup(_Ports) ->
    [ok = madoguchi:stop_http(Ref) || Ref <- [?A, ?B, ?C, ?D]],
    ok.

capability_advertised(#{a := Port}) ->
    Url = "http://127.0.0.1:" ++ integer_to_list(Port) ++ "/mcp",
    Body = json:encode(#{~"jsonrpc" => ~"2.0", ~"id" => 1, ~"method" => ~"initialize"}),
    {ok, {{_, 200, _}, _, Resp}} =
        httpc:request(post, {Url, [], "application/json", Body}, [], [{body_format, binary}]),
    ?assertMatch(
        #{~"result" := #{~"capabilities" := #{~"tools" := #{~"listChanged" := true}}}},
        decode(Resp)
    ).

stream_carries_notifications(#{a := Port}) ->
    Sock = open(Port, []),
    {ok, B1} = until(Sock, ~"200 OK", ~""),
    {ok, B2} = until(Sock, ~"notifications/tools/list_changed", B1),
    ok = slots(~"notify-a", 1),
    [Pid] = pg:get_members(madoguchi:scope(), {stream, ~"notify-a"}),
    Pid ! {madoguchi_notify, ~"{\"a\":1}\n\nevent: forged"},
    Pid ! {madoguchi_notify, ~"{\"a\":1}\revent: forged"},
    Pid ! unexpected,
    Pid ! {'DOWN', make_ref(), process, self(), gone},
    ok = madoguchi:notify(~"notify-a", ~"notifications/resources/list_changed"),
    {ok, Before, B3} = upto(Sock, ~"notifications/resources/list_changed", B2),
    ?assertEqual(nomatch, binary:match(Before, ~"forged")),
    ?assertEqual({message_queue_len, 0}, process_info(Pid, message_queue_len)),
    ok = madoguchi:tools_changed(~"notify-a"),
    {ok, B4} = until(Sock, ~"notifications/tools/list_changed", B3),
    ?assertMatch({ok, _}, until(Sock, ~": keepalive", B4)),
    ok = gen_tcp:close(Sock),
    ok = slots(~"notify-a", 0).

stream_needs_event_stream_accept(#{a := Port}) ->
    Sock = open(Port, [], "application/json"),
    ?assertMatch({ok, _}, until(Sock, ~"406", ~"")),
    gen_tcp:close(Sock).

stream_checks_origin(#{a := Port}) ->
    Sock = open(Port, ["Origin: http://evil.example.com\r\n"]),
    ?assertMatch({ok, _}, until(Sock, ~"403", ~"")),
    gen_tcp:close(Sock).

cap_holds_under_burst(#{a := A, b := B}) ->
    Self = self(),
    Openers = [spawn_link(fun() -> opener(Self, A) end) || _ <- lists:seq(1, 120)],
    Codes = [
        receive
            {code, Pid, Code} -> Code
        after 10000 -> timeout
        end
     || Pid <- Openers
    ],
    ?assertEqual(10, length([C || C <- Codes, C =:= 200])),
    ?assertEqual(110, length([C || C <- Codes, C =:= 503])),
    Other = open(B, []),
    ?assertMatch({ok, _}, until(Other, ~"200 OK", ~"")),
    ok = gen_tcp:close(Other),
    [Pid ! close || Pid <- Openers],
    ok = slots(~"notify-a", 0).

opener(Parent, Port) ->
    Sock = open(Port, []),
    Code =
        case gen_tcp:recv(Sock, 12, 5000) of
            {ok, <<"HTTP/1.1 ", Status:3/binary>>} -> binary_to_integer(Status);
            _ -> error
        end,
    Parent ! {code, self(), Code},
    receive
        close -> gen_tcp:close(Sock)
    end.

peer_is_capped(#{b := Port}) ->
    Open = [open(Port, []) || _ <- [1, 2]],
    ok = slots(~"notify-b", 2),
    Third = open(Port, []),
    ?assertMatch({ok, _}, until(Third, ~"503", ~"")),
    [gen_tcp:close(S) || S <- [Third | Open]],
    ok = slots(~"notify-b", 0).

stream_ends_at_max_age(#{c := Port}) ->
    Sock = open(Port, []),
    {ok, B1} = until(Sock, ~"200 OK", ~""),
    ?assertMatch({ok, _}, until(Sock, ~"\r\n0\r\n\r\n", B1)),
    ok = slots(~"notify-c", 0),
    gen_tcp:close(Sock).

custom_group_routes(#{d := Port}) ->
    Sock = open(Port, []),
    {ok, B1} = until(Sock, ~"200 OK", ~""),
    ok = slots({test, custom}, 1),
    ok = madoguchi:notify(~"notify-d", ~"notifications/by_name"),
    ok = madoguchi:notify({test, custom}, ~"notifications/by_group"),
    {ok, Before, _} = upto(Sock, ~"notifications/by_group", B1),
    ?assertEqual(nomatch, binary:match(Before, ~"by_name")),
    ok = gen_tcp:close(Sock),
    ok = slots({test, custom}, 0).

survives_two_code_loads(#{a := Port}) ->
    Sock = open(Port, []),
    {ok, B1} = until(Sock, ~"200 OK", ~""),
    ok = slots(~"notify-a", 1),
    Last = reload(Sock, B1, 2),
    ?assert(code:soft_purge(?HANDLER)),
    ok = madoguchi:tools_changed(~"notify-a"),
    ?assertMatch({ok, _}, until(Sock, ~"notifications/tools/list_changed", Last)),
    ok = gen_tcp:close(Sock),
    ok = slots(~"notify-a", 0).

reload(_Sock, Acc, 0) ->
    Acc;
reload(Sock, Acc, N) ->
    {?HANDLER, Bin, File} = code:get_object_code(?HANDLER),
    ?assert(code:soft_purge(?HANDLER)),
    {module, ?HANDLER} = code:load_binary(?HANDLER, File, Bin),
    Method = <<"notifications/load_", (integer_to_binary(N))/binary>>,
    ok = madoguchi:notify(~"notify-a", Method),
    {ok, Rest} = until(Sock, Method, Acc),
    reload(Sock, Rest, N - 1).

streams_end_when_slots_restart(#{a := Port}) ->
    Sock = open(Port, []),
    {ok, B1} = until(Sock, ~"200 OK", ~""),
    ok = slots(~"notify-a", 1),
    Old =
        case whereis(madoguchi_slots) of
            Pid when is_pid(Pid) -> Pid
        end,
    exit(Old, kill),
    ?assertMatch({ok, _}, until(Sock, ~"\r\n0\r\n\r\n", B1)),
    ok = gen_tcp:close(Sock),
    ok = restarted(Old, 100),
    Again = open(Port, []),
    ?assertMatch({ok, _}, until(Again, ~"200 OK", ~"")),
    ok = slots(~"notify-a", 1),
    ok = gen_tcp:close(Again),
    ok = slots(~"notify-a", 0).

restarted(Old, Tries) when Tries > 0 ->
    case {whereis(madoguchi_slots), whereis(madoguchi:scope())} of
        {New, Scope} when is_pid(New), New =/= Old, is_pid(Scope) ->
            ok;
        _ ->
            timer:sleep(20),
            restarted(Old, Tries - 1)
    end.

bad_options_refused() ->
    ?assertEqual(
        {error, {bad_option, keepalive}},
        madoguchi:start_http(server(~"x"), #{port => 0, ref => bad, keepalive => 10})
    ),
    ?assertEqual(
        {error, {bad_option, max_streams}},
        madoguchi:start_http(server(~"x"), #{port => 0, ref => bad, max_streams => 0})
    ),
    ?assertEqual(
        {error, {bad_option, max_streams_per_peer}},
        madoguchi:start_http(server(~"x"), #{port => 0, ref => bad, max_streams_per_peer => 0})
    ),
    ?assertEqual(
        {error, {bad_option, max_stream_age}},
        madoguchi:start_http(server(~"x"), #{port => 0, ref => bad, max_stream_age => 0})
    ),
    ?assertEqual({error, keepalive}, madoguchi:stream_opts(#{keepalive => ~"25000"})),
    ?assertEqual({error, max_stream_age}, madoguchi:stream_opts(#{max_stream_age => 1.5})),
    ?assertMatch(
        {ok, #{keepalive := 25000, max_streams_per_peer := 4}}, madoguchi:stream_opts(#{})
    ).

decode(Body) when is_binary(Body) ->
    json:decode(Body).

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

upto(Sock, Pattern, Acc) ->
    case binary:match(Acc, Pattern) of
        nomatch ->
            case gen_tcp:recv(Sock, 0, 2000) of
                {ok, Data} when is_binary(Data) ->
                    upto(Sock, Pattern, <<Acc/binary, Data/binary>>);
                {error, _} = Error ->
                    Error
            end;
        {At, Len} ->
            {ok, binary:part(Acc, 0, At), binary:part(Acc, At + Len, byte_size(Acc) - At - Len)}
    end.

slots(Group, N) ->
    slots(Group, N, 100).

slots(Group, N, 0) ->
    {slots, Group, N, madoguchi_slots:count({streams, Group})};
slots(Group, N, Tries) ->
    case madoguchi_slots:count({streams, Group}) of
        N ->
            ok;
        _ ->
            timer:sleep(20),
            slots(Group, N, Tries - 1)
    end.
