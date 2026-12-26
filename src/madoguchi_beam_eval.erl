-module(madoguchi_beam_eval).
-moduledoc """
MCP tool `beam_eval`: evaluate Erlang expressions on the node. DEVELOPMENT
ONLY. It runs arbitrary code with the full rights of the node.

Off twice over: the tool is not in `madoguchi_beam:tools/0`
(`madoguchi_beam:tools(#{eval => true})` lists it), and even when listed it
refuses to run unless the `madoguchi` application env `beam_eval` is `true`:

```erlang
%% config/dev.config
[{madoguchi, [{beam_eval, true}]}].
```

Each call is logged at `notice` (`mcp_beam_eval`) with the code's size and
hash, not the code, which may carry secrets. The expressions run in a
fresh, unlinked process with a heap cap and a timeout (default 5000 ms, at
most 30000 ms); a process that runs over is killed. Output written with
`io:format/2` and friends is captured (up to 8192 bytes) instead of reaching
the node's stdout, which on the stdio transport would corrupt the MCP stream.
The result is rendered like every other tool output: depth-limited, redacted,
size-capped.

What it does not contain: processes the code spawns outlive the call; scanning
the code creates its atoms; the code can do anything the node can, and the
cookie redaction on its output is no barrier to code that wants the cookie.

Prefer the stdio transport for a server that lists it, so no socket exists,
and never allow-list it in the client (in Claude Code, keep
`mcp__<server>__beam_eval` out of `permissions.allow`) so every call asks.
""".
-behaviour(madoguchi_tool).

-include_lib("kernel/include/logger.hrl").

-export([name/0, description/0, input_schema/0, annotations/0, call/1]).
-export([eval/2, capture/1]).

-define(TIMEOUT, 5000).
-define(MAX_TIMEOUT, 30000).
-define(MAX_CODE, 16384).
-define(MAX_OUTPUT, 8192).

-doc false.
-spec name() -> binary().
name() -> ~"beam_eval".

-doc false.
-spec description() -> binary().
description() ->
    ~"Evaluate Erlang expressions on the running node (development only) and return the value of the last one plus anything printed. Example: `lists:sum([1,2,3]).` Each call runs in a fresh process with no bindings carried over.".

-doc false.
-spec input_schema() -> map().
input_schema() ->
    #{
        ~"type" => ~"object",
        ~"properties" => #{
            ~"code" => #{
                ~"type" => ~"string",
                ~"description" => ~"Erlang expressions separated by commas, ending in a dot."
            },
            ~"timeout" => #{
                ~"type" => ~"integer",
                ~"minimum" => 1,
                ~"maximum" => ?MAX_TIMEOUT,
                ~"description" => ~"Milliseconds before the evaluation is killed (default 5000)."
            }
        },
        ~"required" => [~"code"]
    }.

-doc false.
-spec annotations() -> madoguchi_tool:annotations().
annotations() ->
    #{
        title => ~"Evaluate Erlang (dev only)",
        readOnlyHint => false,
        destructiveHint => true,
        idempotentHint => false,
        openWorldHint => true
    }.

-doc false.
-spec call(map()) -> {ok, binary()} | {error, binary()}.
call(Args) ->
    case madoguchi_beam:eval_enabled() of
        true -> start(Args);
        false -> {error, ~"beam_eval is disabled on this node"}
    end.

start(#{~"code" := Code} = Args) when is_binary(Code), byte_size(Code) =< ?MAX_CODE ->
    Timeout = timeout(maps:get(~"timeout", Args, ?TIMEOUT)),
    ?LOG_NOTICE(#{event => mcp_beam_eval, bytes => byte_size(Code), hash => erlang:phash2(Code)}),
    Capture = spawn(?MODULE, capture, [self()]),
    Result = madoguchi_beam:run(?MODULE, eval, [Code, Capture], Timeout),
    case reply(Result, output(Capture)) of
        {ok, Text} -> {ok, madoguchi_beam:text(Text)};
        {error, Text} -> {error, madoguchi_beam:text(Text)}
    end;
start(#{~"code" := Code}) when is_binary(Code) ->
    {error, ~"code is too long"};
start(_) ->
    {error, ~"code is required"}.

timeout(T) when is_integer(T), T >= 1 -> min(T, ?MAX_TIMEOUT);
timeout(_) -> ?TIMEOUT.

reply({ok, {value, Value}}, Output) when is_binary(Value) ->
    {ok, iolist_to_binary([Value, printed(Output)])};
reply({ok, {error, Message}}, Output) when is_binary(Message) ->
    {error, iolist_to_binary([Message, printed(Output)])};
reply({error, timeout}, Output) ->
    {error, iolist_to_binary([~"evaluation timed out and was killed", printed(Output)])};
reply({error, too_large}, Output) ->
    {error,
        iolist_to_binary([~"evaluation exceeded its heap limit and was killed", printed(Output)])};
reply(_, Output) ->
    {error, iolist_to_binary([~"evaluation failed", printed(Output)])}.

printed(<<>>) -> <<>>;
printed(Output) -> [~"\n\nOutput:\n", Output].

-doc false.
-spec eval(binary(), pid()) -> {value, binary()} | {error, binary()}.
eval(Code, Capture) ->
    true = group_leader(Capture, self()),
    case parse(Code) of
        {ok, Exprs} ->
            try erl_eval:exprs(Exprs, erl_eval:new_bindings()) of
                {value, Value, _} -> {value, madoguchi_beam:render(Value)}
            catch
                Class:Reason:Stack ->
                    {error,
                        iolist_to_binary([
                            ~"exception: ",
                            madoguchi_beam:render({Class, Reason, lists:sublist(Stack, 5)})
                        ])}
            end;
        {error, _} = Error ->
            Error
    end.

parse(Code) ->
    Trimmed = rtrim(Code),
    Source =
        case binary:longest_common_suffix([Trimmed, ~"."]) of
            1 -> Trimmed;
            _ -> [Trimmed, ~"."]
        end,
    case unicode:characters_to_list(Source) of
        Chars when is_list(Chars) -> scan(Chars);
        _ -> {error, ~"code is not valid UTF-8"}
    end.

rtrim(~"") ->
    ~"";
rtrim(Bin) ->
    case binary:last(Bin) of
        C when C =:= $\s; C =:= $\n; C =:= $\r; C =:= $\t ->
            rtrim(binary:part(Bin, 0, byte_size(Bin) - 1));
        _ ->
            Bin
    end.

scan(Chars) ->
    case erl_scan:string(Chars) of
        {ok, Tokens, _} ->
            case erl_parse:parse_exprs(Tokens) of
                {ok, Exprs} -> {ok, Exprs};
                {error, {_, Mod, Desc}} -> {error, syntax(Mod, Desc)}
            end;
        {error, {_, Mod, Desc}, _} ->
            {error, syntax(Mod, Desc)}
    end.

syntax(Mod, Desc) ->
    iolist_to_binary([~"syntax error: ", Mod:format_error(Desc)]).

output(Capture) ->
    Ref = monitor(process, Capture),
    Capture ! {get, self()},
    receive
        {output, Capture, Bin} ->
            demonitor(Ref, [flush]),
            Bin;
        {'DOWN', Ref, process, Capture, _} ->
            <<>>
    after 1000 ->
        demonitor(Ref, [flush]),
        exit(Capture, kill),
        <<>>
    end.

-doc false.
-spec capture(pid()) -> ok.
capture(Owner) ->
    loop(monitor(process, Owner), ~"").

-spec loop(reference(), binary()) -> ok.
loop(Ref, Acc) ->
    receive
        {io_request, From, ReplyAs, Request} when is_pid(From) ->
            {Reply, Acc1} = request(Request, Acc),
            From ! {io_reply, ReplyAs, Reply},
            loop(Ref, Acc1);
        {get, From} when is_pid(From) ->
            From ! {output, self(), madoguchi_beam:clip(Acc, ?MAX_OUTPUT)},
            ok;
        {'DOWN', Ref, process, _, _} ->
            ok;
        _ ->
            loop(Ref, Acc)
    end.

-spec request(term(), binary()) -> {term(), binary()}.
request({put_chars, Enc, Chars}, Acc) ->
    append(Enc, Chars, Acc);
request({put_chars, Enc, M, F, A}, Acc) when is_atom(M), is_atom(F), is_list(A) ->
    try apply(M, F, A) of
        Chars -> append(Enc, Chars, Acc)
    catch
        _:_ -> {{error, put_chars}, Acc}
    end;
request({put_chars, Chars}, Acc) ->
    append(latin1, Chars, Acc);
request({put_chars, M, F, A}, Acc) ->
    request({put_chars, latin1, M, F, A}, Acc);
request({requests, Requests}, Acc) when is_list(Requests) ->
    requests(Requests, {ok, Acc});
request(getopts, Acc) ->
    {[{binary, false}, {encoding, unicode}], Acc};
request({setopts, _}, Acc) ->
    {ok, Acc};
request(_, Acc) ->
    {{error, enotsup}, Acc}.

requests([], {Reply, Acc}) ->
    {Reply, Acc};
requests([R | Rest], {_, Acc}) ->
    requests(Rest, request(R, Acc)).

append(Enc, Chars, Acc) ->
    case byte_size(Acc) > ?MAX_OUTPUT of
        true ->
            {ok, Acc};
        false ->
            case unicode:characters_to_binary(Chars, Enc) of
                Bin when is_binary(Bin) -> {ok, <<Acc/binary, Bin/binary>>};
                _ -> {{error, put_chars}, Acc}
            end
    end.
