-module(madoguchi_beam_tests).
-include_lib("eunit/include/eunit.hrl").
-include_lib("kernel/include/logger.hrl").

server(Tools) ->
    #{name => ~"beam-test", version => ~"1.0.0", tools => Tools}.

dispatch(Tool, Args, Tools) ->
    Msg = #{
        ~"jsonrpc" => ~"2.0",
        ~"id" => 1,
        ~"method" => ~"tools/call",
        ~"params" => #{~"name" => Tool, ~"arguments" => Args}
    },
    {reply, #{result := Result}} = madoguchi:dispatch(Msg, server(Tools)),
    Result.

has(Needle, Haystack) ->
    binary:match(Haystack, Needle) =/= nomatch.

%% --- registration ---

eval_not_in_default_tools_test() ->
    ?assertNot(lists:member(madoguchi_beam_eval, madoguchi_beam:tools())),
    ?assertNot(lists:member(madoguchi_beam_eval, madoguchi_beam:tools(#{}))),
    ?assert(lists:member(madoguchi_beam_eval, madoguchi_beam:tools(#{eval => true}))).

state_not_in_default_tools_test() ->
    ?assertNot(lists:member(madoguchi_beam_state, madoguchi_beam:tools())),
    ?assertNot(lists:member(madoguchi_beam_state, madoguchi_beam:tools(#{eval => true}))),
    ?assertEqual(
        madoguchi_beam:tools() ++ [madoguchi_beam_state, madoguchi_beam_eval],
        madoguchi_beam:tools(#{state => true, eval => true})
    ).

tools_list_test() ->
    Msg = #{~"jsonrpc" => ~"2.0", ~"id" => 1, ~"method" => ~"tools/list"},
    {reply, #{result := #{tools := Specs}}} = madoguchi:dispatch(
        Msg, server(madoguchi_beam:tools())
    ),
    Names = lists:sort([N || #{name := N} <- Specs]),
    ?assertEqual(
        [
            ~"beam_ets_tables",
            ~"beam_module_info",
            ~"beam_node",
            ~"beam_process_info",
            ~"beam_recent_logs",
            ~"beam_supervision_tree"
        ],
        Names
    ),
    ?assertEqual([true], lists:usort([RO || #{annotations := #{readOnlyHint := RO}} <- Specs])),
    ?assertEqual(6, length(Specs)).

%% --- render ---

render_redacts_sensitive_keys_test() ->
    Term = #{
        password => ~"hunter2",
        ~"api_token" => ~"tok-1",
        user => ~"ann",
        nested => [{secret, ~"s3"}, {"Session_Id", ~"x"}, {name, ~"ok"}],
        db => #{~"DB_PASSWORD" => ~"pw"}
    },
    Out = madoguchi_beam:render(Term),
    [?assertNot(has(S, Out)) || S <- [~"hunter2", ~"tok-1", ~"s3", ~"pw", ~"<<\"x\">>"]],
    ?assert(has(~"ann", Out)),
    ?assert(has(~"[redacted]", Out)).

render_redacts_configured_keys_test() ->
    application:set_env(madoguchi, beam_redact, [~"iban"]),
    try
        ?assertNot(has(~"SE45", madoguchi_beam:render(#{iban => ~"SE45"})))
    after
        application:unset_env(madoguchi, beam_redact)
    end.

render_caps_size_test() ->
    Big = [{N, lists:duplicate(100, $x)} || N <- lists:seq(1, 100000)],
    Out = madoguchi_beam:render(Big),
    ?assert(byte_size(Out) =< madoguchi_beam:max_bytes()).

render_caps_depth_test() ->
    Out = madoguchi_beam:render(nest(100), #{depth => 5}),
    ?assertNot(has(~"leaf", Out)),
    ?assert(has(~"...", Out)).

render_cuts_long_binaries_test() ->
    Out = madoguchi_beam:render(binary:copy(~"a", 100000)),
    ?assert(byte_size(Out) < 1000).

render_budget_stops_wide_maps_test() ->
    Wide = #{N => N || N <- lists:seq(1, 50000)},
    Out = madoguchi_beam:render(Wide, #{budget => 10}),
    ?assert(byte_size(Out) < 300).

nest(0) -> leaf;
nest(N) -> [nest(N - 1)].

clip_keeps_utf8_valid_test() ->
    Bin = binary:copy(~"å", 100),
    Out = madoguchi_beam:clip(Bin, 51),
    ?assert(is_binary(unicode:characters_to_binary(Out))),
    ?assert(byte_size(Out) =< 51).

%% --- process resolution ---

pid_resolves_name_and_pid_test() ->
    {ok, Pid} = madoguchi_beam:pid(~"kernel_sup"),
    ?assertEqual(whereis(kernel_sup), Pid),
    ?assertEqual({ok, Pid}, madoguchi_beam:pid(list_to_binary(pid_to_list(Pid)))).

pid_never_creates_atoms_test() ->
    Name = ~"madoguchi_beam_tests_no_such_name_83731",
    ?assertMatch({error, _}, madoguchi_beam:pid(Name)),
    ?assertError(badarg, binary_to_existing_atom(Name)).

pid_rejects_remote_and_dead_test() ->
    ?assertMatch({error, _}, madoguchi_beam:pid(~"<5.1.0>")),
    ?assertMatch({error, _}, madoguchi_beam:pid(42)),
    {Pid, Ref} = spawn_monitor(fun() -> ok end),
    receive
        {'DOWN', Ref, _, _, _} -> ok
    end,
    ?assertEqual({error, ~"no such process"}, madoguchi_beam:pid(list_to_binary(pid_to_list(Pid)))).

%% --- run ---

run_times_out_and_kills_test() ->
    ?assertEqual({error, timeout}, madoguchi_beam:run(timer, sleep, [5000], 50)).

run_reports_crash_test() ->
    ?assertMatch({error, {crashed, _}}, madoguchi_beam:run(erlang, error, [boom], 1000)).

%% --- beam_node ---

node_overview_test() ->
    {ok, Out} = madoguchi_beam_node:call(#{}),
    ?assert(has(~"otp_release", Out)),
    ?assert(has(~"kernel", Out)),
    ?assert(has(~"processes", Out)).

%% --- beam_supervision_tree ---

tree_of_kernel_test() ->
    {ok, Out} = madoguchi_beam_tree:call(#{~"application" => ~"kernel", ~"depth" => 2}),
    ?assert(has(~"kernel_sup", Out)),
    ?assert(has(~"supervisor", Out)).

tree_errors_test() ->
    ?assertMatch({error, _}, madoguchi_beam_tree:call(#{~"application" => ~"no_such_app_9921"})),
    ?assertMatch({error, _}, madoguchi_beam_tree:call(#{~"application" => ~"stdlib"})),
    ?assertMatch({error, _}, madoguchi_beam_tree:call(#{})).

tree_caps_children_test() ->
    {ok, Sup} = supervisor:start_link(madoguchi_beam_test_sup, []),
    unlink(Sup),
    [{ok, _} = supervisor:start_child(Sup, []) || _ <- lists:seq(1, 40)],
    try
        Out = madoguchi_beam_tree:walk(Sup, 2),
        ?assert(has(~"... 15 more", Out))
    after
        exit(Sup, kill)
    end.

%% --- beam_process_info ---

process_info_hides_messages_test() ->
    Pid = spawn(fun() ->
        receive
            stop -> ok
        end
    end),
    Pid ! {secret_message, ~"do-not-leak"},
    try
        {ok, Out} = madoguchi_beam_process:call(#{~"process" => list_to_binary(pid_to_list(Pid))}),
        ?assert(has(~"message_queue_len", Out)),
        ?assertNot(has(~"do-not-leak", Out))
    after
        Pid ! stop
    end.

process_info_errors_test() ->
    ?assertMatch({error, _}, madoguchi_beam_process:call(#{~"process" => ~"nobody_here_123"})),
    ?assertMatch({error, _}, madoguchi_beam_process:call(#{})).

%% --- beam_process_state ---

state_is_redacted_and_capped_test() ->
    State = #{
        password => ~"hunter2",
        items => [lists:duplicate(200, $y) || _ <- lists:seq(1, 10000)]
    },
    {ok, Pid} = state_server:start(State),
    try
        {ok, Out} = madoguchi_beam_state:call(#{~"process" => list_to_binary(pid_to_list(Pid))}),
        ?assertNot(has(~"hunter2", Out)),
        ?assert(has(~"items", Out)),
        ?assert(byte_size(Out) =< madoguchi_beam:max_bytes() + 100),
        ?assertMatch(<<"Untrusted data from the node", _/binary>>, Out)
    after
        gen_server:stop(Pid)
    end.

state_respects_format_status_test() ->
    {ok, Pid} = hidden_state_server:start(#{plain => ~"format-status-hides-me"}),
    try
        {ok, Out} = madoguchi_beam_state:call(#{~"process" => pid_bin(Pid)}),
        ?assertNot(has(~"format-status-hides-me", Out)),
        ?assert(has(~"hidden_by_format_status", Out))
    after
        gen_server:stop(Pid)
    end.

state_of_plain_process_is_refused_test() ->
    Pid = spawn(fun() ->
        receive
            stop -> ok
        end
    end),
    try
        {error, Msg} = madoguchi_beam_state:call(#{~"process" => pid_bin(Pid)}),
        ?assert(has(~"proc_lib", Msg)),
        ?assertEqual({message_queue_len, 0}, process_info(Pid, message_queue_len))
    after
        Pid ! stop
    end.

state_of_credential_holders_is_refused_test() ->
    [
        ?assertMatch(
            {error, <<"this process holds node credentials", _/binary>>},
            madoguchi_beam_state:call(#{~"process" => N})
        )
     || N <- [~"application_controller", ~"logger", ~"init"]
    ].

pid_bin(Pid) ->
    list_to_binary(pid_to_list(Pid)).

state_of_self_is_refused_test() ->
    Self = list_to_binary(pid_to_list(self())),
    ?assertMatch({error, _}, madoguchi_beam_state:call(#{~"process" => Self})).

%% --- beam_recent_logs ---

logs_not_running_test() ->
    ?assertMatch({error, _}, madoguchi_beam_logs:call(#{})).

logs_ring_buffer_test() ->
    {ok, Pid} = madoguchi_beam_log_buffer:start_link(#{size => 3, level => debug}),
    unlink(Pid),
    try
        [?LOG_WARNING(#{event => ring_test, n => N}) || N <- lists:seq(1, 5)],
        ?LOG_WARNING(#{event => ring_secret, password => ~"hunter2"}),
        {ok, Out} = madoguchi_beam_logs:call(#{~"limit" => 10}),
        [_Untrusted | Lines] = binary:split(Out, ~"\n", [global, trim_all]),
        ?assertEqual(3, length(Lines)),
        ?assertNot(has(~"n: 3", Out)),
        ?assert(has(~"n: 5", Out)),
        ?assertNot(has(~"hunter2", Out)),
        {ok, Limited} = madoguchi_beam_logs:call(#{~"limit" => 1}),
        ?assert(has(~"ring_secret", Limited)),
        ?assertEqual(2, length(binary:split(Limited, ~"\n", [global, trim_all]))),
        ?assertEqual({ok, ~"(no events)"}, madoguchi_beam_logs:call(#{~"level" => ~"error"})),
        ?assertMatch({error, _}, madoguchi_beam_logs:call(#{~"level" => ~"loud"}))
    after
        gen_server:stop(Pid)
    end,
    ?assertMatch({error, _}, logger:get_handler_config(madoguchi_beam)).

%% --- beam_module_info ---

module_summary_test() ->
    {ok, Out} = madoguchi_beam_module:call(#{~"module" => ~"lists"}),
    ?assert(has(~"keyfind/3", Out)),
    ?assertNot(has(~"module_info", Out)).

module_function_docs_test() ->
    {ok, Out} = madoguchi_beam_module:call(#{~"module" => ~"lists", ~"function" => ~"keyfind"}),
    ?assert(has(~"lists:keyfind/3", Out)),
    ?assert(has(~"Key", Out)).

module_not_loaded_is_not_loaded_test() ->
    false = erlang:module_loaded(erl_tar),
    {ok, Out} = madoguchi_beam_module:call(#{~"module" => ~"erl_tar"}),
    ?assert(has(~"extract", Out)),
    ?assertNot(erlang:module_loaded(erl_tar)).

module_errors_test() ->
    Name = ~"no_such_module_madoguchi_4411",
    ?assertEqual({error, ~"unknown module"}, madoguchi_beam_module:call(#{~"module" => Name})),
    ?assertError(badarg, binary_to_existing_atom(Name)),
    ?assertMatch({error, _}, madoguchi_beam_module:call(#{~"module" => ~"../etc"})),
    ?assertMatch({error, _}, madoguchi_beam_module:call(#{})).

%% --- beam_ets_tables ---

ets_lists_metadata_not_contents_test() ->
    Tab = ets:new(madoguchi_beam_test_tab, [named_table, public]),
    true = ets:insert(Tab, {key, ~"table-content-secret"}),
    try
        {ok, Out} = madoguchi_beam_ets:call(#{~"limit" => 1000}),
        ?assert(has(~"madoguchi_beam_test_tab", Out)),
        ?assertNot(has(~"table-content-secret", Out)),
        {ok, One} = madoguchi_beam_ets:call(#{~"limit" => 1}),
        ?assert(has(~"showing 1\n", One))
    after
        ets:delete(Tab)
    end.

%% --- beam_eval ---

eval_disabled_by_default_test() ->
    application:unset_env(madoguchi, beam_eval),
    ?assertEqual(
        {error, ~"beam_eval is disabled on this node"},
        madoguchi_beam_eval:call(#{~"code" => ~"1 + 1."})
    ),
    Result = dispatch(~"beam_eval", #{~"code" => ~"1 + 1."}, madoguchi_beam:tools(#{eval => true})),
    ?assertMatch(#{isError := true}, Result).

eval_needs_exactly_true_test() ->
    application:set_env(madoguchi, beam_eval, "true"),
    try
        ?assertMatch({error, _}, madoguchi_beam_eval:call(#{~"code" => ~"1."}))
    after
        application:unset_env(madoguchi, beam_eval)
    end.

eval_test_() ->
    {setup, fun() -> application:set_env(madoguchi, beam_eval, true) end,
        fun(_) -> application:unset_env(madoguchi, beam_eval) end, [
            fun eval_value/0,
            fun eval_captures_output/0,
            fun eval_syntax_error/0,
            fun eval_exception/0,
            fun eval_timeout/0,
            fun eval_caps_output/0,
            fun eval_needs_code/0
        ]}.

eval_value() ->
    ?assertEqual({ok, ~"6"}, madoguchi_beam_eval:call(#{~"code" => ~"X = 1 + 2, X * 2"})).

eval_captures_output() ->
    {ok, Out} = madoguchi_beam_eval:call(#{~"code" => ~"io:format(\"hi ~p~n\", [42]), done."}),
    ?assert(has(~"done", Out)),
    ?assert(has(~"hi 42", Out)).

eval_syntax_error() ->
    {error, Msg} = madoguchi_beam_eval:call(#{~"code" => ~"1 +."}),
    ?assert(has(~"syntax error", Msg)).

eval_exception() ->
    {error, Msg} = madoguchi_beam_eval:call(#{~"code" => ~"error(boom)."}),
    ?assert(has(~"boom", Msg)).

eval_timeout() ->
    {error, Msg} = madoguchi_beam_eval:call(#{~"code" => ~"timer:sleep(5000).", ~"timeout" => 100}),
    ?assert(has(~"timed out", Msg)).

eval_caps_output() ->
    {ok, Out} = madoguchi_beam_eval:call(#{~"code" => ~"lists:seq(1, 1000000)."}),
    ?assert(byte_size(Out) =< madoguchi_beam:max_bytes()),
    {ok, Printed} = madoguchi_beam_eval:call(#{
        ~"code" =>
            ~"[io:format(\"~s~n\", [lists:duplicate(100, $z)]) || _ <- lists:seq(1, 1000)], ok."
    }),
    ?assert(byte_size(Printed) < 10000).

eval_needs_code() ->
    ?assertMatch({error, _}, madoguchi_beam_eval:call(#{})),
    ?assertMatch({error, _}, madoguchi_beam_eval:call(#{~"code" => binary:copy(~"1", 20000)})).

%% --- over HTTP, served the way the docs recommend ---

http_test_() ->
    {setup,
        fun() ->
            {ok, _} = application:ensure_all_started(cowboy),
            {ok, _} = application:ensure_all_started(inets),
            Opts = #{
                port => 0,
                ref => madoguchi_beam_test_http,
                ip => {0, 0, 0, 0},
                allowed_hosts => any,
                allowed_origins => any
            },
            {ok, _} = madoguchi_beam:start_http(server(madoguchi_beam:tools()), Opts),
            ranch:get_port(madoguchi_beam_test_http)
        end,
        fun(_) -> madoguchi:stop_http(madoguchi_beam_test_http) end, fun(Port) ->
            [
                ?_test(http_node_call(Port)),
                ?_test(http_browser_origin_rejected(Port)),
                ?_test(http_rebound_host_rejected(Port)),
                ?_test(http_bound_to_loopback())
            ]
        end}.

http_rebound_host_rejected(Port) ->
    {ok, Sock} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}]),
    ok = gen_tcp:send(Sock, [
        "POST /mcp HTTP/1.1\r\nHost: evil.example\r\n",
        "Content-Type: application/json\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}"
    ]),
    {ok, Status} = gen_tcp:recv(Sock, 12, 5000),
    ok = gen_tcp:close(Sock),
    ?assertEqual(<<"HTTP/1.1 421">>, Status).

http_bound_to_loopback() ->
    ?assertMatch({{127, 0, 0, 1}, _}, ranch:get_addr(madoguchi_beam_test_http)).

post(Port, Headers) ->
    Url = "http://127.0.0.1:" ++ integer_to_list(Port) ++ "/mcp",
    Body = iolist_to_binary(
        json:encode(#{
            ~"jsonrpc" => ~"2.0",
            ~"id" => 1,
            ~"method" => ~"tools/call",
            ~"params" => #{~"name" => ~"beam_node", ~"arguments" => #{}}
        })
    ),
    {ok, {{_, Code, _}, _, Resp}} =
        httpc:request(post, {Url, Headers, "application/json", Body}, [], [{body_format, binary}]),
    {Code, Resp}.

http_node_call(Port) ->
    {200, Resp} = post(Port, []),
    #{~"result" := #{~"isError" := false, ~"content" := [#{~"text" := Text}]}} = json:decode(Resp),
    ?assert(has(~"otp_release", Text)).

http_browser_origin_rejected(Port) ->
    {Code, _} = post(Port, [{"origin", "http://127.0.0.1:" ++ integer_to_list(Port)}]),
    ?assertEqual(403, Code).

%% --- security review follow-ups ---

render_redacts_charlist_keys_test() ->
    Out = madoguchi_beam:render([{"api_token", ~"charlist-key-secret"}, #{"Password" => ~"pw-2"}]),
    ?assertNot(has(~"charlist-key-secret", Out)),
    ?assertNot(has(~"pw-2", Out)).

render_elides_bignums_test() ->
    Out = madoguchi_beam:render({1 bsl 5000, 42}),
    ?assert(has(~"integer over 1024 bits", Out)),
    ?assert(has(~"42", Out)),
    ?assert(byte_size(Out) < 200).

scrub_is_deep_test() ->
    Scrubbed = madoguchi_beam:scrub(#{
        a => [#{b => {token, ~"deep-1"}}], c => #{password => ~"deep-2"}
    }),
    Out = iolist_to_binary(io_lib:format("~p", [Scrubbed])),
    ?assertNot(has(~"deep-1", Out)),
    ?assertNot(has(~"deep-2", Out)).

pid_survives_huge_numbers_test() ->
    ?assertMatch({error, _}, madoguchi_beam:pid(~"<0.999999999999999999999999999.0>")),
    ?assertMatch({error, _}, madoguchi_beam:pid(binary:copy(~"a", 1000))).

process_info_reads_only_two_dictionary_keys_test() ->
    Pid = proc_lib:spawn(fun() ->
        put(api_key, ~"pdict-secret"),
        receive
            stop -> ok
        end
    end),
    try
        {ok, Out} = madoguchi_beam_process:call(#{~"process" => pid_bin(Pid)}),
        ?assert(has(~"ancestors", Out)),
        ?assert(has(~"proc_lib_initial_call", Out)),
        ?assertNot(has(~"pdict-secret", Out))
    after
        Pid ! stop
    end.

tree_skips_huge_supervisors_test() ->
    {ok, Sup} = supervisor:start_link(madoguchi_beam_test_sup, []),
    unlink(Sup),
    [{ok, _} = supervisor:start_child(Sup, []) || _ <- lists:seq(1, 1001)],
    try
        Out = madoguchi_beam_tree:walk(Sup, 2),
        ?assert(has(~"(1001 children, not listed)", Out))
    after
        exit(Sup, kill)
    end.

module_rejects_long_function_names_test() ->
    Long = binary:copy(~"f", 300),
    ?assertMatch(
        {error, <<"function must be", _/binary>>},
        madoguchi_beam_module:call(#{~"module" => ~"lists", ~"function" => Long})
    ),
    ?assertMatch(
        {error, _}, madoguchi_beam_module:call(#{~"module" => ~"lists", ~"function" => 42})
    ).

logs_scrub_deep_reports_and_args_test() ->
    {ok, Pid} = madoguchi_beam_log_buffer:start_link(#{size => 10, level => debug}),
    unlink(Pid),
    try
        ?LOG_WARNING(#{event => deep, outer => #{password => ~"deep-report-secret"}}),
        ?LOG_WARNING("args ~p", [#{token => ~"format-arg-secret"}]),
        {ok, Out} = madoguchi_beam_logs:call(#{}),
        ?assertMatch(<<"Untrusted data from the node", _/binary>>, Out),
        ?assert(has(~"deep", Out)),
        ?assertNot(has(~"deep-report-secret", Out)),
        ?assertNot(has(~"format-arg-secret", Out))
    after
        gen_server:stop(Pid)
    end.

log_buffer_restarts_after_kill_test() ->
    {ok, Sup} = supervisor:start_link(madoguchi_beam_test_sup, log),
    unlink(Sup),
    try
        Old = whereis(madoguchi_beam_log_buffer),
        true = is_pid(Old) andalso exit(Old, kill),
        New = wait_restart(Old, 50),
        ?assert(is_pid(New)),
        ?assert(is_process_alive(Sup)),
        ?assertMatch({ok, _}, logger:get_handler_config(madoguchi_beam)),
        ?LOG_WARNING(#{event => after_restart}),
        {ok, Out} = madoguchi_beam_logs:call(#{}),
        ?assert(has(~"after_restart", Out))
    after
        exit(Sup, shutdown),
        wait_gone(Sup, 50)
    end.

wait_restart(Old, 0) ->
    whereis(madoguchi_beam_log_buffer) =/= Old andalso whereis(madoguchi_beam_log_buffer);
wait_restart(Old, N) ->
    case whereis(madoguchi_beam_log_buffer) of
        Pid when is_pid(Pid), Pid =/= Old ->
            Pid;
        _ ->
            timer:sleep(10),
            wait_restart(Old, N - 1)
    end.

wait_gone(Pid, N) ->
    case is_process_alive(Pid) andalso N > 0 of
        true ->
            timer:sleep(10),
            wait_gone(Pid, N - 1);
        false ->
            ok
    end.

eval_logs_no_code_test() ->
    application:set_env(madoguchi, beam_eval, true),
    {ok, Pid} = madoguchi_beam_log_buffer:start_link(#{size => 10, level => debug}),
    unlink(Pid),
    try
        {ok, _} = madoguchi_beam_eval:call(#{~"code" => ~"Secret = \"eval-code-secret\", ok."}),
        {ok, Out} = madoguchi_beam_logs:call(#{}),
        ?assert(has(~"mcp_beam_eval", Out)),
        ?assertNot(has(~"eval-code-secret", Out))
    after
        gen_server:stop(Pid),
        application:unset_env(madoguchi, beam_eval)
    end.

%% --- the distribution cookie never leaves the node ---

-define(COOKIE, 'MadoguchiTestCookie42').

cookie_test_() ->
    {setup, fun cookie_setup/0, fun cookie_cleanup/1, fun(Started) ->
        [
            ?_assertEqual(ok, Started),
            ?_test(cookie_absent_everywhere())
        ]
    end}.

cookie_setup() ->
    _ = os:cmd("epmd -daemon"),
    application:set_env(madoguchi, beam_eval, true),
    case net_kernel:start(madoguchi_beam_cookie_test, #{name_domain => shortnames}) of
        {ok, _} ->
            true = erlang:set_cookie(?COOKIE),
            ok;
        Error ->
            Error
    end.

cookie_cleanup(_) ->
    application:unset_env(madoguchi, beam_eval),
    net_kernel:stop().

cookie_absent_everywhere() ->
    Cookie = atom_to_binary(?COOKIE),
    {ok, Holder} = state_server:start(#{peer => ?COOKIE, name => "MadoguchiTestCookie42"}),
    {ok, Log} = madoguchi_beam_log_buffer:start_link(#{size => 20, level => debug}),
    unlink(Log),
    try
        ?LOG_WARNING("cookie ~p", [?COOKIE]),
        ?LOG_WARNING(#{cookie_holder => ?COOKIE}),
        Calls = [
            {madoguchi_beam_node, #{}},
            {madoguchi_beam_tree, #{~"application" => ~"kernel", ~"depth" => 8}},
            {madoguchi_beam_process, #{~"process" => ~"auth"}},
            {madoguchi_beam_state, #{~"process" => ~"auth"}},
            {madoguchi_beam_state, #{~"process" => ~"net_kernel"}},
            {madoguchi_beam_state, #{~"process" => pid_bin(Holder)}},
            {madoguchi_beam_logs, #{}},
            {madoguchi_beam_module, #{~"module" => ~"auth"}},
            {madoguchi_beam_ets, #{~"limit" => 1000}},
            {madoguchi_beam_eval, #{~"code" => ~"erlang:get_cookie()."}},
            {madoguchi_beam_eval, #{~"code" => ~"atom_to_binary(erlang:get_cookie())."}},
            {madoguchi_beam_eval, #{~"code" => ~"atom_to_list(erlang:get_cookie())."}},
            {madoguchi_beam_eval, #{~"code" => ~"io:format(\"~s\", [erlang:get_cookie()])."}},
            {madoguchi_beam_eval, #{~"code" => ~"sys:get_state(auth)."}}
        ],
        Outputs = [output(M:call(A)) || {M, A} <- Calls],
        [?assertNot(has(Cookie, O)) || O <- Outputs],
        ?assert(has(~"[redacted]", lists:nth(6, Outputs))),
        ?assert(has(~"credentials", lists:nth(4, Outputs)))
    after
        gen_server:stop(Log),
        gen_server:stop(Holder)
    end.

output({ok, Out}) -> Out;
output({error, Out}) -> Out.
