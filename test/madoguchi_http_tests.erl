-module(madoguchi_http_tests).
-include_lib("eunit/include/eunit.hrl").

-define(REF, madoguchi_test_http).

server() ->
    #{name => ~"http-test", version => ~"1.0.0", tools => [echo_tool]}.

http_test_() ->
    {setup, fun setup/0, fun cleanup/1, fun(Port) ->
        [
            ?_test(initialize_over_http(Port)),
            ?_test(tools_call_over_http(Port)),
            ?_test(notification_over_http(Port)),
            ?_test(method_not_allowed_over_http(Port)),
            ?_test(same_host_origin_allowed(Port)),
            ?_test(foreign_origin_rejected(Port)),
            ?_test(bad_accept_rejected(Port)),
            ?_test(json_accept_allowed(Port)),
            ?_test(unsupported_protocol_version_rejected(Port)),
            ?_test(supported_protocol_version_allowed(Port)),
            ?_test(rebound_host_rejected(Port)),
            ?_test(loopback_hosts_allowed(Port))
        ]
    end}.

hosts_test_() ->
    {setup,
        fun() ->
            {ok, _} = application:ensure_all_started(cowboy),
            {ok, _} = madoguchi:start_http(server(), #{
                port => 0, ref => madoguchi_test_wide, ip => {0, 0, 0, 0}
            }),
            {ok, _} = madoguchi:start_http(server(), #{
                port => 0, ref => madoguchi_test_named, allowed_hosts => [~"MCP.example.com"]
            }),
            {ranch:get_port(madoguchi_test_wide), ranch:get_port(madoguchi_test_named)}
        end,
        fun(_) ->
            ok = madoguchi:stop_http(madoguchi_test_wide),
            ok = madoguchi:stop_http(madoguchi_test_named)
        end,
        fun({Wide, Named}) ->
            [
                ?_assertEqual(200, raw_post(Wide, "mcp.example.com")),
                ?_assertEqual(200, raw_post(Named, "mcp.example.com")),
                ?_assertEqual(421, raw_post(Named, "127.0.0.1"))
            ]
        end}.

setup() ->
    {ok, _} = application:ensure_all_started(cowboy),
    {ok, _} = application:ensure_all_started(inets),
    {ok, _} = madoguchi:start_http(server(), #{port => 0, ref => ?REF}),
    ranch:get_port(?REF).

cleanup(_Port) ->
    ok = madoguchi:stop_http(?REF).

post(Port, Map) ->
    post(Port, Map, []).

post(Port, Map, Headers) ->
    Url = "http://127.0.0.1:" ++ integer_to_list(Port) ++ "/mcp",
    Body = iolist_to_binary(json:encode(Map)),
    {ok, {{_, Code, _}, _Headers, RespBody}} =
        httpc:request(
            post, {Url, Headers, "application/json", Body}, [], [{body_format, binary}]
        ),
    {Code, RespBody}.

init_req() ->
    #{~"jsonrpc" => ~"2.0", ~"id" => 1, ~"method" => ~"initialize", ~"params" => #{}}.

initialize_over_http(Port) ->
    {Code, Body} = post(Port, #{
        ~"jsonrpc" => ~"2.0", ~"id" => 1, ~"method" => ~"initialize", ~"params" => #{}
    }),
    ?assertEqual(200, Code),
    ?assertMatch(#{~"result" := #{~"protocolVersion" := ~"2025-11-25"}}, json:decode(Body)).

tools_call_over_http(Port) ->
    {Code, Body} = post(Port, #{
        ~"jsonrpc" => ~"2.0",
        ~"id" => 2,
        ~"method" => ~"tools/call",
        ~"params" => #{~"name" => ~"echo", ~"arguments" => #{~"message" => ~"ping"}}
    }),
    ?assertEqual(200, Code),
    ?assertMatch(
        #{~"result" := #{~"content" := [#{~"text" := ~"ping"}], ~"isError" := false}},
        json:decode(Body)
    ).

notification_over_http(Port) ->
    {Code, _Body} = post(Port, #{~"jsonrpc" => ~"2.0", ~"method" => ~"notifications/initialized"}),
    ?assertEqual(202, Code).

method_not_allowed_over_http(Port) ->
    Url = "http://127.0.0.1:" ++ integer_to_list(Port) ++ "/mcp",
    {ok, {{_, Code, _}, _Headers, _Body}} = httpc:request(get, {Url, []}, [], []),
    ?assertEqual(405, Code).

same_host_origin_allowed(Port) ->
    Origin = "http://127.0.0.1:" ++ integer_to_list(Port),
    {Code, _Body} = post(Port, init_req(), [{"origin", Origin}]),
    ?assertEqual(200, Code).

foreign_origin_rejected(Port) ->
    {Code, _Body} = post(Port, init_req(), [{"origin", "http://evil.example.com"}]),
    ?assertEqual(403, Code).

bad_accept_rejected(Port) ->
    {Code, _Body} = post(Port, init_req(), [{"accept", "text/html"}]),
    ?assertEqual(406, Code).

json_accept_allowed(Port) ->
    {Code, _Body} = post(Port, init_req(), [{"accept", "application/json"}]),
    ?assertEqual(200, Code).

unsupported_protocol_version_rejected(Port) ->
    Req = #{~"jsonrpc" => ~"2.0", ~"id" => 9, ~"method" => ~"ping", ~"params" => #{}},
    {Code, _Body} = post(Port, Req, [{"mcp-protocol-version", "1999-01-01"}]),
    ?assertEqual(400, Code).

supported_protocol_version_allowed(Port) ->
    Req = #{~"jsonrpc" => ~"2.0", ~"id" => 9, ~"method" => ~"ping", ~"params" => #{}},
    {Code, _Body} = post(Port, Req, [{"mcp-protocol-version", "2025-06-18"}]),
    ?assertEqual(200, Code).

rebound_host_rejected(Port) ->
    ?assertEqual(421, raw_post(Port, "evil.example")),
    ?assertEqual(421, raw_post(Port, "evil.example:" ++ integer_to_list(Port))).

loopback_hosts_allowed(Port) ->
    ?assertEqual(200, raw_post(Port, "127.0.0.1")),
    ?assertEqual(200, raw_post(Port, "localhost:" ++ integer_to_list(Port))),
    ?assertEqual(200, raw_post(Port, "[::1]:" ++ integer_to_list(Port))).

raw_post(Port, Host) ->
    Body = json:encode(init_req()),
    {ok, Sock} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}]),
    ok = gen_tcp:send(Sock, [
        "POST /mcp HTTP/1.1\r\nHost: ",
        Host,
        "\r\nContent-Type: application/json\r\nContent-Length: ",
        integer_to_list(iolist_size(Body)),
        "\r\nConnection: close\r\n\r\n",
        Body
    ]),
    {ok, Status} = gen_tcp:recv(Sock, 12, 5000),
    ok = gen_tcp:close(Sock),
    case Status of
        <<"HTTP/1.1 ", Code:3/binary>> -> binary_to_integer(Code)
    end.
