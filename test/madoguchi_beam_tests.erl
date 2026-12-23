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
            ~"beam_process_state",
            ~"beam_recent_logs",
            ~"beam_supervision_tree"
        ],
        Names
    ),
    ?assertEqual([true], lists:usort([RO || #{annotations := #{readOnlyHint := RO}} <- Specs])),
    ?assertEqual(7, length(Specs)).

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
    [?assertNot(has(S, Out)) || S <- [~"hunter2", ~"tok-1", ~"s3", ~"pw"]],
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
        ?assert(byte_size(Out) =< madoguchi_beam:max_bytes())
    after
        gen_server:stop(Pid)
    end.

state_of_plain_process_times_out_test_() ->
    {timeout, 10, fun() ->
        Pid = spawn(fun() ->
            receive
                stop -> ok
            end
        end),
        try
            ?assertMatch(
                {error, _},
                madoguchi_beam_state:call(#{~"process" => list_to_binary(pid_to_list(Pid))})
            )
        after
            Pid ! stop
        end
    end}.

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
        Lines = binary:split(Out, ~"\n", [global, trim_all]),
        ?assertEqual(3, length(Lines)),
        ?assertNot(has(~"n: 3", Out)),
        ?assert(has(~"n: 5", Out)),
        ?assertNot(has(~"hunter2", Out)),
        {ok, Limited} = madoguchi_beam_logs:call(#{~"limit" => 1}),
        ?assert(has(~"ring_secret", Limited)),
        ?assertEqual(1, length(binary:split(Limited, ~"\n", [global, trim_all]))),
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
            Opts = #{port => 0, ref => madoguchi_beam_test_http, allowed_origins => []},
            {ok, _} = madoguchi:start_http(server(madoguchi_beam:tools()), Opts),
            ranch:get_port(madoguchi_beam_test_http)
        end,
        fun(_) -> madoguchi:stop_http(madoguchi_beam_test_http) end, fun(Port) ->
            [
                ?_test(http_node_call(Port)),
                ?_test(http_browser_origin_rejected(Port))
            ]
        end}.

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
