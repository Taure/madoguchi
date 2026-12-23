-module(madoguchi_beam_state).
-moduledoc """
MCP tool `beam_process_state`: `sys:get_state/2` of a process, fetched and
rendered in a separate heap-capped process, with sensitive-looking keys
redacted and the output size-capped. See `m:madoguchi_beam`.
""".
-behaviour(madoguchi_tool).

-export([name/0, description/0, input_schema/0, annotations/0, call/1]).
-export([fetch/2]).

-define(TIMEOUT, 2000).
-define(DEPTH, 8).
-define(MAX_DEPTH, 20).

-spec name() -> binary().
name() -> ~"beam_process_state".

-spec description() -> binary().
description() ->
    ~"The internal state of an OTP process (gen_server, gen_statem, supervisor, ...) via sys:get_state. Output is depth-limited and size-capped; values under sensitive-looking keys (password, secret, token, cookie, ...) are redacted.".

-spec input_schema() -> map().
input_schema() ->
    #{
        ~"type" => ~"object",
        ~"properties" => #{
            ~"process" => #{
                ~"type" => ~"string",
                ~"description" => ~"A registered name or a local pid such as <0.123.0>."
            },
            ~"depth" => #{
                ~"type" => ~"integer",
                ~"minimum" => 1,
                ~"maximum" => ?MAX_DEPTH,
                ~"description" => ~"How deep to print nested terms (default 8)."
            }
        },
        ~"required" => [~"process"]
    }.

-spec annotations() -> madoguchi_tool:annotations().
annotations() ->
    #{title => ~"Process state", readOnlyHint => true, openWorldHint => false}.

-spec call(map()) -> {ok, binary()} | {error, binary()}.
call(#{~"process" := Ref} = Args) ->
    Depth = depth(maps:get(~"depth", Args, ?DEPTH)),
    case madoguchi_beam:pid(Ref) of
        {ok, Pid} -> state(Pid, Depth);
        {error, _} = Error -> Error
    end;
call(_) ->
    {error, ~"process is required"}.

depth(D) when is_integer(D), D >= 1 -> min(D, ?MAX_DEPTH);
depth(_) -> ?DEPTH.

state(Pid, _Depth) when Pid =:= self() ->
    {error, ~"cannot read the state of the process serving this request"};
state(Pid, Depth) ->
    case madoguchi_beam:run(?MODULE, fetch, [Pid, Depth], ?TIMEOUT + 1000) of
        {ok, {ok, Text}} when is_binary(Text) -> {ok, Text};
        {ok, {error, Message}} when is_binary(Message) -> {error, Message};
        {ok, _} -> {error, ~"could not get the state"};
        {error, too_large} -> {error, ~"the state is too large to fetch"};
        {error, timeout} -> {error, ~"timed out getting the state"};
        {error, _} -> {error, ~"could not get the state"}
    end.

-doc false.
-spec fetch(pid(), pos_integer()) -> {ok, binary()} | {error, binary()}.
fetch(Pid, Depth) ->
    try sys:get_state(Pid, ?TIMEOUT) of
        State -> {ok, madoguchi_beam:render(State, #{depth => Depth})}
    catch
        exit:{timeout, _} ->
            {error, ~"timed out: the process is busy or does not handle system messages"};
        exit:{noproc, _} ->
            {error, ~"no such process"};
        _:_ ->
            {error, ~"the process does not answer sys:get_state"}
    end.
